#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Primary (Neon EU) -> Standby (RU PG16 VM) Sync Engine
# ==============================================================================
# Safety Guarantees:
#   1. Requires explicit STANDBY_WRITE_ENABLED=false (unset or any other value -> ABORT).
#   2. Atomic lock prevents parallel sync runs.
#   3. Strict URI construction via URL parser (no fragile string slicing; query params preserved).
#   4. Never prints passwords or connection strings to logs.
#   5. Restores into isolated staging DB, verifies mandatory tables (users, orders,
#      client_profiles) and exact row count match (users & orders) against Primary.
#   6. Preserves previous working DB as <RU_TARGET_DB>_prev until the NEXT successful sync.
#   7. Automatic rollback if staging -> target rename fails.
#   8. Updates dr_sync_heartbeat ONLY after the swapped target DB passes verification.
# ==============================================================================
set -euo pipefail

# 1. Fail-closed write-mode guard: MUST be explicitly "false"
if [ "${STANDBY_WRITE_ENABLED:-}" != "false" ]; then
  echo "ABORT: STANDBY_WRITE_ENABLED must be explicitly set to 'false' (got '${STANDBY_WRITE_ENABLED:-<unset>}'). Refusing to run sync."
  exit 10
fi

: "${PRIMARY_RO_DATABASE_URL:?PRIMARY_RO_DATABASE_URL (read-only source URI) is required}"
: "${RU_ADMIN_DATABASE_URL:?RU_ADMIN_DATABASE_URL (RU PG16 admin URI) is required}"

RU_TARGET_DB="${RU_TARGET_DB:-alibros_ru_dr}"
RU_STAGING_DB="${RU_STAGING_DB:-alibros_ru_dr_staging}"
BACKUP_OLD_DB="${RU_TARGET_DB}_prev"
LOCK_DIR="${SYNC_LOCK_DIR:-/tmp/alibros-sync-neon-to-ru.lock.d}"

# Validate DB identifiers strictly
for ident in "${RU_TARGET_DB}" "${RU_STAGING_DB}" "${BACKUP_OLD_DB}"; do
  if ! printf '%s' "${ident}" | grep -Eq '^[a-zA-Z_][a-zA-Z0-9_]{0,62}$'; then
    echo "ERROR: Invalid PostgreSQL database identifier '${ident}'."
    exit 12
  fi
done

# 2. Portable atomic concurrency lock (works on Linux & macOS)
LOCK_ACQUIRED="false"
acquire_lock() {
  if mkdir "${LOCK_DIR}" 2>/dev/null; then
    printf '%s\n' "$$" > "${LOCK_DIR}/pid"
    LOCK_ACQUIRED="true"
    return 0
  fi

  # Check if existing lock belongs to a dead process
  if [ -f "${LOCK_DIR}/pid" ]; then
    local existing_pid
    existing_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
    if [ -n "${existing_pid}" ] && kill -0 "${existing_pid}" 2>/dev/null; then
      echo "ABORT: Another sync-neon-to-ru.sh instance is already running (PID ${existing_pid})."
      exit 11
    fi
    rm -rf "${LOCK_DIR}"
    if mkdir "${LOCK_DIR}" 2>/dev/null; then
      printf '%s\n' "$$" > "${LOCK_DIR}/pid"
      LOCK_ACQUIRED="true"
      return 0
    fi
  fi

  echo "ABORT: Could not acquire sync lock at ${LOCK_DIR}."
  exit 11
}

DUMP_FILE=""
cleanup() {
  if [ -n "${DUMP_FILE}" ] && [ -f "${DUMP_FILE}" ]; then
    rm -f "${DUMP_FILE}"
  fi
  if [ "${LOCK_ACQUIRED}" = "true" ]; then
    rm -rf "${LOCK_DIR}"
  fi
}
trap cleanup EXIT

acquire_lock

# 3. Safely build PostgreSQL connection URI for a specific database name (never logs credentials)
build_db_uri() {
  local target_db="$1"
  BASE_URI="${RU_ADMIN_DATABASE_URL}" TARGET_DB="${target_db}" python3 -c '
import os, sys
from urllib.parse import urlsplit, urlunsplit

raw = os.environ["BASE_URI"]
target_db = os.environ["TARGET_DB"]
parts = urlsplit(raw)
if parts.scheme not in ("postgres", "postgresql"):
    sys.stderr.write("ERROR: Invalid PostgreSQL URI scheme\n")
    sys.exit(1)
updated = urlunsplit((parts.scheme, parts.netloc, "/" + target_db, parts.query, parts.fragment))
sys.stdout.write(updated)
'
}

RU_STAGING_URL="$(build_db_uri "${RU_STAGING_DB}")"
RU_TARGET_URL="$(build_db_uri "${RU_TARGET_DB}")"

DUMP_FILE="$(mktemp /tmp/alibros-sync.XXXXXX.dump)"
chmod 600 "${DUMP_FILE}"

START_TS="$(date +%s)"
echo "[$(date -u +%FT%TZ)] Starting Primary -> RU Standby sync (target=${RU_TARGET_DB}, staging=${RU_STAGING_DB})..."

# 4. Read source baseline counts (users, orders) before dump
PRIMARY_COUNTS="$(psql "${PRIMARY_RO_DATABASE_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
PRIMARY_USERS_CNT="${PRIMARY_COUNTS%%,*}"
PRIMARY_ORDERS_CNT="${PRIMARY_COUNTS##*,}"
echo "Source counts captured: users=${PRIMARY_USERS_CNT}, orders=${PRIMARY_ORDERS_CNT}"

# 5. Dump from Primary with bounded retry (3 attempts, backoff)
ATTEMPT=0
MAX_ATTEMPTS=3
until pg_dump --format=custom --no-owner --no-acl --compress=6 "${PRIMARY_RO_DATABASE_URL}" -f "${DUMP_FILE}"; do
  ATTEMPT=$((ATTEMPT + 1))
  if [ "${ATTEMPT}" -ge "${MAX_ATTEMPTS}" ]; then
    echo "ERROR: pg_dump failed after ${MAX_ATTEMPTS} attempts."
    exit 1
  fi
  SLEEP_SEC=$((ATTEMPT * 10))
  echo "WARN: pg_dump attempt ${ATTEMPT} failed; retrying in ${SLEEP_SEC}s..."
  sleep "${SLEEP_SEC}"
done

# 6. Restore into isolated staging database
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${RU_STAGING_DB}' AND pid <> pg_backend_pid();" >/dev/null
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RU_STAGING_DB}\";"
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${RU_STAGING_DB}\";"
pg_restore --no-owner --no-acl --exit-on-error -d "${RU_STAGING_URL}" "${DUMP_FILE}"

# 7. Verify mandatory tables exist in staging: users, orders, client_profiles
MISSING_TABLES="$(psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 -t -A -c "
  SELECT string_agg(tbl, ',') FROM (
    SELECT unnest(ARRAY['users', 'orders', 'client_profiles']) AS tbl
  ) t
  WHERE to_regclass('public.' || tbl) IS NULL;
")"
if [ -n "${MISSING_TABLES}" ]; then
  echo "ERROR: Mandatory tables missing in staging DB (${RU_STAGING_DB}): ${MISSING_TABLES}. Aborting swap."
  exit 2
fi
echo "Mandatory tables verified in staging: users, orders, client_profiles."

# Optional test-only hook (strictly for automated verification of row-count mismatch abort)
if [ -n "${SYNC_TEST_INJECT_SQL:-}" ]; then
  psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 -c "${SYNC_TEST_INJECT_SQL}" >/dev/null
fi

# 8. Strict row-count comparison between source and staging (users & orders)
STAGING_COUNTS="$(psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
STAGING_USERS_CNT="${STAGING_COUNTS%%,*}"
STAGING_ORDERS_CNT="${STAGING_COUNTS##*,}"

if [ "${STAGING_USERS_CNT}" != "${PRIMARY_USERS_CNT}" ] || [ "${STAGING_ORDERS_CNT}" != "${PRIMARY_ORDERS_CNT}" ]; then
  echo "ERROR: Row count mismatch! source=(users=${PRIMARY_USERS_CNT}, orders=${PRIMARY_ORDERS_CNT}) vs staging=(users=${STAGING_USERS_CNT}, orders=${STAGING_ORDERS_CNT}). Aborting swap."
  exit 3
fi
echo "Row count match verified: users=${STAGING_USERS_CNT}, orders=${STAGING_ORDERS_CNT}."

# 9. Safe database swap with rollback; preserve previous working DB as ${BACKUP_OLD_DB}
#    until the NEXT successful sync (never drop ${BACKUP_OLD_DB} after swap).
TARGET_EXISTS="$(psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT 1 FROM pg_database WHERE datname = '${RU_TARGET_DB}';")"

psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('${RU_TARGET_DB}', '${RU_STAGING_DB}', '${BACKUP_OLD_DB}') AND pid <> pg_backend_pid();" >/dev/null

# Remove previous backup ONLY right before rotating current target -> prev
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${BACKUP_OLD_DB}\";"

MOVED_OLD_TO_PREV="false"
if [ "${TARGET_EXISTS}" = "1" ]; then
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${RU_TARGET_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"
  MOVED_OLD_TO_PREV="true"
fi

# Rename staging -> target; on ANY failure, immediately roll back prev -> target!
RENAME_OK="true"
if [ "${SYNC_TEST_FAIL_STAGING_RENAME:-false}" = "true" ]; then
  echo "ERROR: Simulated staging -> target rename failure (SYNC_TEST_FAIL_STAGING_RENAME=true)."
  RENAME_OK="false"
else
  if ! psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${RU_STAGING_DB}\" RENAME TO \"${RU_TARGET_DB}\";"; then
    RENAME_OK="false"
  fi
fi

if [ "${RENAME_OK}" != "true" ]; then
  echo "ERROR: Failed to rename staging '${RU_STAGING_DB}' to '${RU_TARGET_DB}'. Executing rollback..."
  if [ "${MOVED_OLD_TO_PREV}" = "true" ]; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
    echo "ROLLBACK SUCCEEDED: Restored '${BACKUP_OLD_DB}' back to '${RU_TARGET_DB}'."
  fi
  exit 4
fi

echo "Swap succeeded: '${RU_TARGET_DB}' is active; previous DB preserved as '${BACKUP_OLD_DB}'."

# 10. Post-swap verification of new target DB BEFORE updating dr_sync_heartbeat
POST_COUNTS="$(psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
POST_USERS_CNT="${POST_COUNTS%%,*}"
POST_ORDERS_CNT="${POST_COUNTS##*,}"

if [ "${POST_USERS_CNT}" != "${PRIMARY_USERS_CNT}" ] || [ "${POST_ORDERS_CNT}" != "${PRIMARY_ORDERS_CNT}" ]; then
  echo "ERROR: Post-swap verification failed on '${RU_TARGET_DB}'! Skipping heartbeat update."
  exit 5
fi

END_TS="$(date +%s)"
DURATION="$((END_TS - START_TS))"

psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 <<SQL >/dev/null
CREATE TABLE IF NOT EXISTS dr_sync_heartbeat (
  id INT PRIMARY KEY DEFAULT 1,
  last_sync_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  orders_count INT DEFAULT 0,
  users_count INT DEFAULT 0,
  lag_seconds INT DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'OK',
  last_error TEXT
);
INSERT INTO dr_sync_heartbeat (id, last_sync_at, orders_count, users_count, lag_seconds, status, last_error)
VALUES (1, NOW(), ${POST_ORDERS_CNT}, ${POST_USERS_CNT}, ${DURATION}, 'OK', NULL)
ON CONFLICT (id) DO UPDATE SET
  last_sync_at = EXCLUDED.last_sync_at,
  orders_count = EXCLUDED.orders_count,
  users_count = EXCLUDED.users_count,
  lag_seconds = EXCLUDED.lag_seconds,
  status = 'OK',
  last_error = NULL;
SQL

echo "[$(date -u +%FT%TZ)] Sync completed and verified in ${DURATION}s (users=${POST_USERS_CNT}, orders=${POST_ORDERS_CNT}, prev=${BACKUP_OLD_DB})."
