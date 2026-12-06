#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Primary (Neon EU) -> Standby (RU PG16 VM) Sync Engine
# ==============================================================================
# Safety Guarantees:
#   1. Requires explicit STANDBY_WRITE_ENABLED=false (unset or any other value -> ABORT).
#   2. Portable atomic lock prevents parallel sync runs (exit 11).
#   3. Strict URI construction via URL parser (no string slicing; query params preserved).
#   4. Never prints passwords or connection strings to logs.
#   5. Mandatory MVCC snapshot consistency:
#      - Exports a PostgreSQL REPEATABLE READ READ ONLY snapshot via pg_export_snapshot()
#        and passes --snapshot=<id> to pg_dump while counting users/orders inside the
#        SAME MVCC snapshot. If snapshot export fails or is unavailable, sync ABORTS
#        (exit 6) — never falls back to inconsistent pre/post counts.
#   6. Verifies mandatory tables (users, orders, client_profiles) and exact row counts.
#   7. Crash-safe 3-slot swap + self-healing recovery on restart:
#      - Checks actual DB states before every rename/drop.
#      - Never drops the only working copy or _prev before post-swap + heartbeat succeed.
#      - Recovers cleanly if a prior run crashed (e.g. SIGKILL) between renames.
#   8. Full automatic rollback on rename failure, post-swap verification failure, or
#      heartbeat update failure — restoring BOTH active target DB and prior _prev DB.
# ==============================================================================
set -euo pipefail

# 1. Fail-closed write-mode guard: MUST be explicitly "false"
if [ "${STANDBY_WRITE_ENABLED:-}" != "false" ]; then
  echo "ABORT: STANDBY_WRITE_ENABLED must be explicitly set to 'false' (got '${STANDBY_WRITE_ENABLED:-<unset>}'). Refusing to run sync."
  exit 10
fi

# 1b. Fail-fast PostgreSQL client version check (Production Neon is PG 18.7)
PG_DUMP_MAJOR="$(pg_dump --version | sed -nE 's/.* ([0-9]+)\.[0-9]+.*/\1/p')"
if [ -z "${PG_DUMP_MAJOR}" ] || [ "${PG_DUMP_MAJOR}" -lt 18 ]; then
  echo "ABORT: pg_dump major version >= 18 is required to sync Production PG 18.7 (found: $(pg_dump --version))."
  exit 13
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

db_exists() {
  local db_name="$1"
  local found
  found="$(psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -t -A -c \
    "SELECT 1 FROM pg_database WHERE datname = '${db_name}';" 2>/dev/null || true)"
  [ "${found}" = "1" ]
}

terminate_db_sessions() {
  local dbs_sql="$1"
  psql "${RU_ADMIN_DATABASE_URL}" -c \
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN (${dbs_sql}) AND pid <> pg_backend_pid();" >/dev/null 2>&1 || true
}

# Inspect active target DB health & confirmation marker (mandatory tables + dr_sync_heartbeat status).
# Returns: OK | PENDING_POST_SWAP | NO_HEARTBEAT | NO_ROW | INCOMPLETE | QUERY_FAILED | <other status>
target_hb_status() {
  local missing_t
  missing_t="$(psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 -t -A -c "
    SELECT COALESCE(string_agg(tbl, ','), '') FROM (
      SELECT unnest(ARRAY['users', 'orders', 'client_profiles']) AS tbl
    ) t WHERE to_regclass('public.' || tbl) IS NULL;
  " 2>/dev/null || echo "QUERY_FAILED")"
  if [ "${missing_t}" = "QUERY_FAILED" ]; then
    echo "QUERY_FAILED"
    return 0
  fi
  if [ -n "${missing_t}" ]; then
    echo "INCOMPLETE"
    return 0
  fi

  local has_hb
  has_hb="$(psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 -t -A -c \
    "SELECT CASE WHEN to_regclass('public.dr_sync_heartbeat') IS NULL THEN 'NO' ELSE 'YES' END;" 2>/dev/null || echo "QUERY_FAILED")"
  if [ "${has_hb}" = "QUERY_FAILED" ]; then
    echo "QUERY_FAILED"
    return 0
  fi
  if [ "${has_hb}" != "YES" ]; then
    echo "NO_HEARTBEAT"
    return 0
  fi

  local st
  st="$(psql "${RU_TARGET_URL}" -v ON_ERROR_STOP=1 -t -A -c \
    "SELECT COALESCE(NULLIF(status, ''), 'UNKNOWN') FROM dr_sync_heartbeat WHERE id = 1;" 2>/dev/null || echo "QUERY_FAILED")"
  if [ -z "${st}" ]; then
    echo "NO_ROW"
  else
    echo "${st}"
  fi
}

# Self-healing recovery: if a previous run crashed (e.g. SIGKILL) mid-rotation or
# between staging->target and heartbeat confirmation, inspect actual DB existence
# AND the dr_sync_heartbeat confirmation marker, and restore consistent (target, _prev)
# state BEFORE syncing. Never drops the only working copy or _prev_retiring before confirmation.
recover_interrupted_rotation() {
  local has_t="false" has_p="false" has_r="false"
  if db_exists "${RU_TARGET_DB}"; then has_t="true"; fi
  if db_exists "${BACKUP_OLD_DB}"; then has_p="true"; fi
  if db_exists "${RETIRING_PREV_DB}"; then has_r="true"; fi

  if [ "${has_t}" = "false" ] && [ "${has_p}" = "true" ]; then
    echo "RECOVERY: Target '${RU_TARGET_DB}' missing after interrupted rotation; restoring '${BACKUP_OLD_DB}' -> '${RU_TARGET_DB}'..."
    terminate_db_sessions "'${BACKUP_OLD_DB}','${RETIRING_PREV_DB}'"
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
    has_t="true"
    has_p="false"
  elif [ "${has_t}" = "false" ] && [ "${has_p}" = "false" ] && [ "${has_r}" = "true" ]; then
    echo "RECOVERY: Both target and '${BACKUP_OLD_DB}' missing; restoring '${RETIRING_PREV_DB}' -> '${RU_TARGET_DB}'..."
    terminate_db_sessions "'${RETIRING_PREV_DB}'"
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${RETIRING_PREV_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
    has_t="true"
    has_r="false"
  fi

  if [ "${has_t}" = "true" ] && [ "${has_p}" = "false" ] && [ "${has_r}" = "true" ]; then
    echo "RECOVERY: Previous backup '${BACKUP_OLD_DB}' missing after interrupted rotation; restoring '${RETIRING_PREV_DB}' -> '${BACKUP_OLD_DB}'..."
    terminate_db_sessions "'${RETIRING_PREV_DB}'"
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${RETIRING_PREV_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"
    has_p="true"
    has_r="false"
  fi

  if [ "${has_t}" = "true" ] && [ "${has_p}" = "true" ] && [ "${has_r}" = "true" ]; then
    # A 3-slot swap was in progress: target is confirmed ONLY if mandatory tables exist
    # AND dr_sync_heartbeat(id=1).status = 'OK'. Otherwise roll back BOTH target and _prev.
    local hb_state
    hb_state="$(target_hb_status)"
    if [ "${hb_state}" != "OK" ]; then
      echo "RECOVERY: Active target '${RU_TARGET_DB}' is NOT confirmed (status=${hb_state}); rolling back from '${BACKUP_OLD_DB}' and '${RETIRING_PREV_DB}'..."
      terminate_db_sessions "'${RU_TARGET_DB}','${BACKUP_OLD_DB}','${RETIRING_PREV_DB}'"
      psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RU_TARGET_DB}\";"
      psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
      psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "ALTER DATABASE \"${RETIRING_PREV_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"
    else
      echo "RECOVERY: Removing stale '${RETIRING_PREV_DB}' ('${RU_TARGET_DB}' confirmed status=OK and '${BACKUP_OLD_DB}' present)."
      terminate_db_sessions "'${RETIRING_PREV_DB}'"
      psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RETIRING_PREV_DB}\";"
    fi
  elif [ "${has_t}" = "true" ] && [ "${has_p}" = "true" ] && [ "${has_r}" = "false" ]; then
    # Handles first-ever swap crash (no prior _prev, so no _prev_retiring) where target was swapped
    # in from staging with PENDING_POST_SWAP and never confirmed by heartbeat.
    local hb_state
    hb_state="$(target_hb_status)"
    if [ "${hb_state}" = "PENDING_POST_SWAP" ]; then
      echo "RECOVERY: Active target '${RU_TARGET_DB}' has unconfirmed status=PENDING_POST_SWAP; rolling back from '${BACKUP_OLD_DB}'..."
      terminate_db_sessions "'${RU_TARGET_DB}','${BACKUP_OLD_DB}'"
      psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RU_TARGET_DB}\";"
      psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
    fi
  fi
}

recover_interrupted_rotation

DUMP_FILE="$(mktemp /tmp/alibros-sync.XXXXXX.dump)"
chmod 600 "${DUMP_FILE}"

START_TS="$(date +%s)"
echo "[$(date -u +%FT%TZ)] Starting Primary -> RU Standby sync (target=${RU_TARGET_DB}, staging=${RU_STAGING_DB})..."

# 4. Mandatory MVCC snapshot-consistent dump + source row counts (users, orders)
#    Strictly requires pg_export_snapshot() + pg_dump --snapshot=<id>.
#    If snapshot export fails or is unavailable, ABORTS immediately (exit 6).
run_consistent_dump_and_count() {
  if [ "${SYNC_TEST_FAIL_SNAPSHOT:-false}" = "true" ]; then
    echo "ERROR: Simulated pg_export_snapshot() unavailability (SYNC_TEST_FAIL_SNAPSHOT=true)." >&2
    return 6
  fi

  PRIMARY_URI="${PRIMARY_RO_DATABASE_URL}" DUMP_PATH="${DUMP_FILE}" python3 -c '
import os, subprocess, sys

uri = os.environ["PRIMARY_URI"]
dump_path = os.environ["DUMP_PATH"]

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

    if not snap_id or "," not in counts:
        try:
            proc.stdin.write("ROLLBACK;\n")
            proc.stdin.flush()
            proc.stdin.close()
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
        sys.stderr.write("ERROR: pg_export_snapshot() failed or unavailable (direct PostgreSQL connection required; transaction poolers are not supported).\n")
        sys.exit(6)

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

    if dump_res.returncode != 0:
        sys.stderr.write("ERROR: pg_dump --snapshot failed.\n")
        sys.exit(1)

    sys.stdout.write(f"SNAPSHOT|{counts}\n")
    sys.exit(0)
except SystemExit:
    raise
except Exception:
    try:
        proc.kill()
        proc.wait(timeout=5)
    except Exception:
        pass
    sys.stderr.write("ERROR: Unexpected failure during MVCC snapshot export/dump.\n")
    sys.exit(6)
'
}

ATTEMPT=0
MAX_ATTEMPTS=3
DUMP_META=""
DUMP_RC=0
while true; do
  set +e
  DUMP_META="$(run_consistent_dump_and_count)"
  DUMP_RC=$?
  set -e

  if [ "${DUMP_RC}" -eq 0 ]; then
    break
  fi
  if [ "${DUMP_RC}" -eq 6 ]; then
    echo "ABORT: Mandatory MVCC snapshot export unavailable. Refusing to sync without a consistent snapshot."
    exit 6
  fi

  ATTEMPT=$((ATTEMPT + 1))
  if [ "${ATTEMPT}" -ge "${MAX_ATTEMPTS}" ]; then
    echo "ERROR: Snapshot pg_dump failed after ${MAX_ATTEMPTS} attempts."
    exit 1
  fi
  SLEEP_SEC=$((ATTEMPT * 5))
  echo "WARN: Snapshot dump attempt ${ATTEMPT} failed; retrying in ${SLEEP_SEC}s..."
  sleep "${SLEEP_SEC}"
done

DUMP_MODE="$(printf '%s' "${DUMP_META}" | cut -d'|' -f1)"
SNAPSHOT_COUNTS="$(printf '%s' "${DUMP_META}" | cut -d'|' -f2)"
echo "Source dump completed (mode=${DUMP_MODE}, snapshot_counts=${SNAPSHOT_COUNTS})."

# 5. Restore into isolated staging database
terminate_db_sessions "'${RU_STAGING_DB}'"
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

# 7. Exact row-count verification between exported MVCC snapshot and staging
STAGING_COUNTS="$(psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 -t -A -c \
  "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
STAGING_USERS_CNT="${STAGING_COUNTS%%,*}"
STAGING_ORDERS_CNT="${STAGING_COUNTS##*,}"

if [ "${STAGING_COUNTS}" != "${SNAPSHOT_COUNTS}" ]; then
  echo "ERROR: Row count mismatch! snapshot=(${SNAPSHOT_COUNTS}) vs staging=(${STAGING_COUNTS}). Aborting swap."
  exit 3
fi
echo "Row count match verified in staging: users=${STAGING_USERS_CNT}, orders=${STAGING_ORDERS_CNT}."

# 7b. Mark staging as PENDING_POST_SWAP BEFORE swap so that any crash between
#     staging->target and heartbeat confirmation is unambiguously distinguishable
#     from a confirmed working database.
SYNC_RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
psql "${RU_STAGING_URL}" -v ON_ERROR_STOP=1 <<SQL >/dev/null
CREATE TABLE IF NOT EXISTS dr_sync_heartbeat (
  id INT PRIMARY KEY DEFAULT 1,
  last_sync_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  orders_count INT DEFAULT 0,
  users_count INT DEFAULT 0,
  lag_seconds INT DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'PENDING_POST_SWAP',
  last_error TEXT,
  sync_run_id TEXT
);
ALTER TABLE dr_sync_heartbeat ADD COLUMN IF NOT EXISTS sync_run_id TEXT;
INSERT INTO dr_sync_heartbeat (id, last_sync_at, orders_count, users_count, lag_seconds, status, last_error, sync_run_id)
VALUES (1, NOW(), ${STAGING_ORDERS_CNT}, ${STAGING_USERS_CNT}, 0, 'PENDING_POST_SWAP', NULL, '${SYNC_RUN_ID}')
ON CONFLICT (id) DO UPDATE SET
  last_sync_at = EXCLUDED.last_sync_at,
  orders_count = EXCLUDED.orders_count,
  users_count = EXCLUDED.users_count,
  lag_seconds = 0,
  status = 'PENDING_POST_SWAP',
  last_error = NULL,
  sync_run_id = EXCLUDED.sync_run_id;
SQL

# 8. Crash-safe, set -e-protected 3-slot swap:
#    Checks actual DB state before every drop/rename and NEVER deletes the only working copy.
rollback_swap() {
  echo "Executing full swap rollback (inspecting actual DB states)..."
  set +e
  terminate_db_sessions "'${RU_TARGET_DB}','${BACKUP_OLD_DB}','${RETIRING_PREV_DB}'"

  # NEVER drop RU_TARGET_DB unless BACKUP_OLD_DB actually exists as the working copy!
  if db_exists "${RU_TARGET_DB}" && db_exists "${BACKUP_OLD_DB}" && [ "${MOVED_STAGING_TO_TARGET}" = "true" ]; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RU_TARGET_DB}\";"
  fi

  if ! db_exists "${RU_TARGET_DB}" && db_exists "${BACKUP_OLD_DB}"; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RU_TARGET_DB}\";"
    echo "ROLLBACK: Restored '${BACKUP_OLD_DB}' -> '${RU_TARGET_DB}'."
  fi

  if ! db_exists "${BACKUP_OLD_DB}" && db_exists "${RETIRING_PREV_DB}"; then
    psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
      "ALTER DATABASE \"${RETIRING_PREV_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"
    echo "ROLLBACK: Restored '${RETIRING_PREV_DB}' -> '${BACKUP_OLD_DB}'."
  fi
  set -e
}

ROTATED_PREV_TO_RETIRING="false"
MOVED_TARGET_TO_PREV="false"
MOVED_STAGING_TO_TARGET="false"

terminate_db_sessions "'${RU_TARGET_DB}','${RU_STAGING_DB}','${BACKUP_OLD_DB}','${RETIRING_PREV_DB}'"

# Step 8a: Rotate existing _prev -> _prev_retiring (protected from set -e)
if db_exists "${BACKUP_OLD_DB}"; then
  if [ "${SYNC_TEST_FAIL_PREV_ROTATE:-false}" = "true" ]; then
    echo "ERROR: Simulated _prev -> _prev_retiring failure."
    rollback_swap
    exit 4
  fi
  if ! psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${BACKUP_OLD_DB}\" RENAME TO \"${RETIRING_PREV_DB}\";"; then
    echo "ERROR: Failed to rotate '${BACKUP_OLD_DB}' -> '${RETIRING_PREV_DB}'."
    rollback_swap
    exit 4
  fi
  ROTATED_PREV_TO_RETIRING="true"
fi

# Step 8b: Rotate current target -> _prev (protected from set -e)
if db_exists "${RU_TARGET_DB}"; then
  if [ "${SYNC_TEST_FAIL_TARGET_ROTATE:-false}" = "true" ]; then
    echo "ERROR: Simulated target -> _prev failure."
    rollback_swap
    exit 4
  fi
  if ! psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
    "ALTER DATABASE \"${RU_TARGET_DB}\" RENAME TO \"${BACKUP_OLD_DB}\";"; then
    echo "ERROR: Failed to rotate '${RU_TARGET_DB}' -> '${BACKUP_OLD_DB}'."
    rollback_swap
    exit 4
  fi
  MOVED_TARGET_TO_PREV="true"
fi

# Step 8c: Rename staging -> target (protected from set -e)
if [ "${SYNC_TEST_FAIL_STAGING_RENAME:-false}" = "true" ]; then
  echo "ERROR: Simulated staging -> target rename failure."
  rollback_swap
  exit 4
fi
if ! psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c \
  "ALTER DATABASE \"${RU_STAGING_DB}\" RENAME TO \"${RU_TARGET_DB}\";"; then
  echo "ERROR: Failed to rename staging '${RU_STAGING_DB}' -> '${RU_TARGET_DB}'."
  rollback_swap
  exit 4
fi
MOVED_STAGING_TO_TARGET="true"

if [ "${SYNC_TEST_CRASH_AFTER_SWAP:-false}" = "true" ]; then
  echo "TEST: Simulating abrupt crash immediately after staging -> target (before post-swap verification)."
  exit 90
fi

# 9. Post-swap verification & heartbeat update — ANY error triggers full rollback!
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

  if [ "${SYNC_TEST_CRASH_BEFORE_HEARTBEAT:-false}" = "true" ]; then
    echo "TEST: Simulating abrupt crash after post-swap verification (before heartbeat update)."
    exit 91
  fi

  if [ "${SYNC_TEST_FAIL_HEARTBEAT:-false}" = "true" ]; then
    echo "ERROR: Simulated dr_sync_heartbeat update failure (SYNC_TEST_FAIL_HEARTBEAT=true)."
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
  last_error TEXT,
  sync_run_id TEXT
);
ALTER TABLE dr_sync_heartbeat ADD COLUMN IF NOT EXISTS sync_run_id TEXT;
INSERT INTO dr_sync_heartbeat (id, last_sync_at, orders_count, users_count, lag_seconds, status, last_error, sync_run_id)
VALUES (1, NOW(), ${STAGING_ORDERS_CNT}, ${STAGING_USERS_CNT}, ${duration}, 'OK', NULL, '${SYNC_RUN_ID}')
ON CONFLICT (id) DO UPDATE SET
  last_sync_at = EXCLUDED.last_sync_at,
  orders_count = EXCLUDED.orders_count,
  users_count = EXCLUDED.users_count,
  lag_seconds = EXCLUDED.lag_seconds,
  status = 'OK',
  last_error = NULL,
  sync_run_id = EXCLUDED.sync_run_id;
SQL
  return 0
}

if ! verify_and_update_heartbeat; then
  echo "ERROR: Post-swap verification or heartbeat update failed on '${RU_TARGET_DB}'!"
  rollback_swap
  exit 5
fi

# 10. ONLY NOW (after target + heartbeat confirmed status=OK) drop the retiring older backup
if [ "${ROTATED_PREV_TO_RETIRING}" = "true" ] \
  && db_exists "${RETIRING_PREV_DB}" \
  && db_exists "${RU_TARGET_DB}" \
  && db_exists "${BACKUP_OLD_DB}" \
  && [ "$(target_hb_status)" = "OK" ]; then
  terminate_db_sessions "'${RETIRING_PREV_DB}'"
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RETIRING_PREV_DB}\";"
fi

FINAL_DURATION="$(($(date +%s) - START_TS))"
echo "[$(date -u +%FT%TZ)] Sync completed and verified in ${FINAL_DURATION}s (mode=${DUMP_MODE}, users=${STAGING_USERS_CNT}, orders=${STAGING_ORDERS_CNT}, prev=${BACKUP_OLD_DB})."
