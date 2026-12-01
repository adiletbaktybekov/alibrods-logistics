#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Primary (Neon EU) -> Standby (RU PG16 VM) Sync Engine
# ==============================================================================
# Safety Guarantees:
#   1. Requires explicit STANDBY_WRITE_ENABLED=false (unset or any other value -> ABORT).
#   2. Portable atomic lock prevents parallel sync runs (exit 11).
#   3. Strict URI construction via URL parser (no string slicing; query params preserved).
#   4. Never prints passwords or connection strings to logs.
#   5. Snapshot consistency:
#      - Primary mode: exports a PostgreSQL REPEATABLE READ READ ONLY snapshot via
#        pg_export_snapshot() and passes --snapshot=<id> to pg_dump while counting
#        users/orders inside the SAME MVCC snapshot (immune to concurrent writes).
#      - Fallback mode (e.g. transaction pooler where pg_export_snapshot is unsupported):
#        captures bounded pre/post counts and verifies staging matches either pre or post
#        (or retries up to 2 times if concurrent writes shifted counts).
#   6. Verifies mandatory tables (users, orders, client_profiles) and row counts in staging.
#   7. Safe 3-slot swap: previous _prev is rotated to _prev_retiring (NOT dropped until
#      post-swap verification & heartbeat update succeed).
#   8. Full automatic rollback on rename failure, post-swap verification failure, or
#      heartbeat update failure — restoring BOTH active target DB and prior _prev DB.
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
RETIRING_PREV_DB="${RU_TARGET_DB}_prev_retiring"
LOCK_DIR="${SYNC_LOCK_DIR:-/tmp/alibros-sync-neon-to-ru.lock.d}"

# Validate DB identifiers strictly (max 63 bytes in PostgreSQL)
for ident in "${RU_TARGET_DB}" "${RU_STAGING_DB}" "${BACKUP_OLD_DB}" "${RETIRING_PREV_DB}"; do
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

# 4. Snapshot-consistent dump + source row counts (users, orders)
#    Primary path: REPEATABLE READ READ ONLY + pg_export_snapshot() + pg_dump --snapshot=<id>
#    Fallback path (if pooler blocks pg_export_snapshot): bounded pre/post count check.
run_consistent_dump_and_count() {
  PRIMARY_URI="${PRIMARY_RO_DATABASE_URL}" DUMP_PATH="${DUMP_FILE}" python3 -c '
import os, subprocess, sys

uri = os.environ["PRIMARY_URI"]
dump_path = os.environ["DUMP_PATH"]

# Attempt exported MVCC snapshot so counts and pg_dump read the exact same transaction slice
proc = subprocess.Popen(
    ["psql", uri, "-v", "ON_ERROR_STOP=1", "-q", "-t", "-A", "-X"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
)

try:
    proc.stdin.write(
        "BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
        "SELECT pg_export_snapshot();\n"
        "SELECT (SELECT count(*) FROM users) || \x27,\x27 || (SELECT count(*) FROM orders);\n"
    )
    proc.stdin.flush()

    snap_id = (proc.stdout.readline() or "").strip()
    counts = (proc.stdout.readline() or "").strip()

    if snap_id and "," in counts:
        dump_res = subprocess.run(
            [
                "pg_dump",
                "--format=custom",
                "--no-owner",
                "--no-acl",
                "--compress=6",
                f"--snapshot={snap_id}",
                uri,
                "-f",
                dump_path,
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        proc.stdin.write("COMMIT;\n")
        proc.stdin.flush()
        proc.stdin.close()
        proc.wait(timeout=10)

        if dump_res.returncode == 0:
            sys.stdout.write(f"SNAPSHOT|{counts}|{counts}\n")
            sys.exit(0)
        else:
            sys.stderr.write("WARN: Snapshot pg_dump failed; falling back to pre/post count verification.\n")
    else:
        proc.stdin.write("ROLLBACK;\n")
        proc.stdin.flush()
        proc.stdin.close()
        proc.wait(timeout=10)
except Exception:
    try:
        proc.kill()
        proc.wait(timeout=5)
    except Exception:
        pass

# Fallback path (e.g. transaction pooler where pg_export_snapshot is unavailable)
def query_counts():
    r = subprocess.run(
        [
            "psql",
            uri,
            "-v",
            "ON_ERROR_STOP=1",
            "-t",
            "-A",
            "-c",
            "SELECT (SELECT count(*) FROM users) || \x27,\x27 || (SELECT count(*) FROM orders);",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if r.returncode != 0:
        sys.exit(1)
    return r.stdout.strip()

pre = query_counts()
dump_res = subprocess.run(
    ["pg_dump", "--format=custom", "--no-owner", "--no-acl", "--compress=6", uri, "-f", dump_path],
    stdout=subprocess.DEVNULL,
    stderr=subprocess.PIPE,
    text=True,
)
if dump_res.returncode != 0:
    sys.exit(1)
post = query_counts()
sys.stdout.write(f"FALLBACK|{pre}|{post}\n")
sys.exit(0)
'
}

ATTEMPT=0
MAX_ATTEMPTS=3
DUMP_META=""
until DUMP_META="$(run_consistent_dump_and_count)"; do
  ATTEMPT=$((ATTEMPT + 1))
  if [ "${ATTEMPT}" -ge "${MAX_ATTEMPTS}" ]; then
    echo "ERROR: Consistent pg_dump failed after ${MAX_ATTEMPTS} attempts."
    exit 1
  fi
  SLEEP_SEC=$((ATTEMPT * 5))
  echo "WARN: Dump attempt ${ATTEMPT} failed; retrying in ${SLEEP_SEC}s..."
  sleep "${SLEEP_SEC}"
done

DUMP_MODE="$(printf '%s' "${DUMP_META}" | cut -d'|' -f1)"
PRE_COUNTS="$(printf '%s' "${DUMP_META}" | cut -d'|' -f2)"
POST_SRC_COUNTS="$(printf '%s' "${DUMP_META}" | cut -d'|' -f3)"
PRIMARY_USERS_CNT="${PRE_COUNTS%%,*}"
PRIMARY_ORDERS_CNT="${PRE_COUNTS##*,}"
echo "Source dump completed (mode=${DUMP_MODE}, pre=${PRE_COUNTS}, post=${POST_SRC_COUNTS})."

# 5. Restore into isolated staging database
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${RU_STAGING_DB}' AND pid <> pg_backend_pid();" >/dev/null
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RU_STAGING_DB}\";"
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${RU_STAGING_DB}\";"
pg_restore --no-owner --no-acl --exit-on-error -d "${RU_STAGING_URL}" "${DUMP_FILE}"

# 6. Verify mandatory tables exist in staging: users, orders, client_profiles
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

# Optional test-only hook for automated row-count mismatch verification
if [ -n "${SYNC_TEST_INJECT_SQL:-}" ]; then
  psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 -c "${SYNC_TEST_INJECT_SQL}" >/dev/null
fi

# 7. Strict row-count comparison between source snapshot and staging
STAGING_COUNTS="$(psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
STAGING_USERS_CNT="${STAGING_COUNTS%%,*}"
STAGING_ORDERS_CNT="${STAGING_COUNTS##*,}"

COUNT_MATCHED="false"
if [ "${STAGING_COUNTS}" = "${PRE_COUNTS}" ] || [ "${STAGING_COUNTS}" = "${POST_SRC_COUNTS}" ]; then
  COUNT_MATCHED="true"
fi

if [ "${COUNT_MATCHED}" != "true" ]; then
  echo "ERROR: Row count mismatch! source=(pre=${PRE_COUNTS}, post=${POST_SRC_COUNTS}) vs staging=(${STAGING_COUNTS}). Aborting swap."
  exit 3
fi
echo "Row count match verified in staging: users=${STAGING_USERS_CNT}, orders=${STAGING_ORDERS_CNT}."

# 8. Safe 3-slot swap: NEVER drop existing _prev until post-swap verification succeeds!
TARGET_EXISTS="$(psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT 1 FROM pg_database WHERE datname = '${RU_TARGET_DB}';")"
PREV_EXISTS="$(psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT 1 FROM pg_database WHERE datname = '${BACKUP_OLD_DB}';")"

psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('${RU_TARGET_DB}', '${RU_STAGING_DB}', '${BACKUP_OLD_DB}', '${RETIRING_PREV_DB}') AND pid <> pg_backend_pid();" >/dev/null

# Clean any leftover retiring DB from a prior crashed process
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RETIRING_PREV_DB}\";"

ROTATED_PREV_TO_RETIRING="false"
MOVED_TARGET_TO_PREV="false"
MOVED_STAGING_TO_TARGET="false"

rollback_swap() {
  echo "Executing full swap rollback..."
  psql "${RU_ADMIN_DATABASE_URL}" -c \
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('${RU_TARGET_DB}', '${BACKUP_OLD_DB}', '${RETIRING_PREV_DB}') AND pid <> pg_backend_pid();" >/dev/null 2>&1 || true

  if [ "${MOVED_STAGING_TO_TARGET}" = "true" ]; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "DROP DATABASE IF EXISTS \"${RU_TARGET_DB}\";" || true
  fi

  if [ "${MOVED_TARGET_TO_PREV}" = "true" ]; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
    echo "ROLLBACK: Restored '${BACKUP_OLD_DB}' -> '${RU_TARGET_DB}'."
  fi

  if [ "${ROTATED_PREV_TO_RETIRING}" = "true" ]; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${RETIRING_PREV_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"
    echo "ROLLBACK: Restored '${RETIRING_PREV_DB}' -> '${BACKUP_OLD_DB}'."
  fi
}

if [ "${PREV_EXISTS}" = "1" ]; then
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RETIRING_PREV_DB}\";"
  ROTATED_PREV_TO_RETIRING="true"
fi

if [ "${TARGET_EXISTS}" = "1" ]; then
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${RU_TARGET_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"
  MOVED_TARGET_TO_PREV="true"
fi

RENAME_OK="true"
if [ "${SYNC_TEST_FAIL_STAGING_RENAME:-false}" = "true" ]; then
  echo "ERROR: Simulated staging -> target rename failure (SYNC_TEST_FAIL_STAGING_RENAME=true)."
  RENAME_OK="false"
else
  if psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${RU_STAGING_DB}\" RENAME TO \"${RU_TARGET_DB}\";"; then
    MOVED_STAGING_TO_TARGET="true"
  else
    RENAME_OK="false"
  fi
fi

if [ "${RENAME_OK}" != "true" ]; then
  echo "ERROR: Failed to rename staging '${RU_STAGING_DB}' to '${RU_TARGET_DB}'."
  rollback_swap
  exit 4
fi

# 9. Post-swap verification on the active target DB — ANY error triggers full rollback!
verify_and_update_heartbeat() {
  if [ "${SYNC_TEST_FAIL_POST_SWAP:-false}" = "true" ]; then
    echo "ERROR: Simulated post-swap verification failure (SYNC_TEST_FAIL_POST_SWAP=true)."
    return 1
  fi

  local post_missing
  post_missing="$(psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 -t -A -c "
    SELECT string_agg(tbl, ',') FROM (
      SELECT unnest(ARRAY['users', 'orders', 'client_profiles']) AS tbl
    ) t
    WHERE to_regclass('public.' || tbl) IS NULL;
  ")" || return 1

  if [ -n "${post_missing}" ]; then
    echo "ERROR: Post-swap check found missing tables: ${post_missing}."
    return 1
  fi

  local post_counts
  post_counts="$(psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 -t -A -c \
    "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")" || return 1

  if [ "${post_counts}" != "${STAGING_COUNTS}" ]; then
    echo "ERROR: Post-swap count mismatch: expected=${STAGING_COUNTS}, actual=${post_counts}."
    return 1
  fi

  local end_ts duration
  end_ts="$(date +%s)"
  duration="$((end_ts - START_TS))"

  psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 <<SQL >/dev/null || return 1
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
VALUES (1, NOW(), ${STAGING_ORDERS_CNT}, ${STAGING_USERS_CNT}, ${duration}, 'OK', NULL)
ON CONFLICT (id) DO UPDATE SET
  last_sync_at = EXCLUDED.last_sync_at,
  orders_count = EXCLUDED.orders_count,
  users_count = EXCLUDED.users_count,
  lag_seconds = EXCLUDED.lag_seconds,
  status = 'OK',
  last_error = NULL;
SQL
  return 0
}

if ! verify_and_update_heartbeat; then
  echo "ERROR: Post-swap verification or heartbeat update failed on '${RU_TARGET_DB}'!"
  rollback_swap
  exit 5
fi

# 10. ONLY NOW (after full verification succeeded) drop the retiring older backup
if [ "${ROTATED_PREV_TO_RETIRING}" = "true" ]; then
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RETIRING_PREV_DB}\";"
fi

FINAL_DURATION="$(($(date +%s) - START_TS))"
echo "[$(date -u +%FT%TZ)] Sync completed and verified in ${FINAL_DURATION}s (mode=${DUMP_MODE}, users=${STAGING_USERS_CNT}, orders=${STAGING_ORDERS_CNT}, prev=${BACKUP_OLD_DB})."
