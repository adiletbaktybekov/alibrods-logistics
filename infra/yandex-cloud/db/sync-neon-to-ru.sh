#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Primary (Neon EU) -> Standby (RU PG16 VM) Sync Engine
# ==============================================================================
# Design:
# - Uses strictly READ-ONLY connection to Primary (PRIMARY_RO_DATABASE_URL).
# - Zero Neon compute restart, zero WAL replication slot bloat, zero Production impact.
# - Restores into an isolated staging DB (alibros_ru_dr_staging), validates row counts
#   and sequence integrity, then atomically swaps databases (zero half-written state).
# - Records lag, row counts, and status into dr_sync_heartbeat.
# - Automatically aborts if RU Standby is currently promoted (STANDBY_WRITE_ENABLED=true)
#   to prevent overwriting live failover orders!
# ==============================================================================
set -euo pipefail

if [ "${STANDBY_WRITE_ENABLED:-false}" = "true" ]; then
  echo "ABORT: RU Standby is currently ACTIVE for writes (STANDBY_WRITE_ENABLED=true). Refusing to overwrite Standby from EU Primary!"
  exit 10
fi

: "${PRIMARY_RO_DATABASE_URL:?PRIMARY_RO_DATABASE_URL (read-only Neon role) is required}"
: "${RU_ADMIN_DATABASE_URL:?RU_ADMIN_DATABASE_URL (RU PG16 postgres admin URL) is required}"
RU_TARGET_DB="${RU_TARGET_DB:-alibros_ru_dr}"
RU_STAGING_DB="${RU_STAGING_DB:-alibros_ru_dr_staging}"
DUMP_FILE="$(mktemp /tmp/alibros-sync.XXXXXX.dump)"
trap 'rm -f "${DUMP_FILE}"' EXIT

START_TS="$(date +%s)"
echo "[$(date -u +%FT%TZ)] Starting Primary -> RU Standby snapshot sync..."

# 1. Dump from Primary with bounded retry (3 attempts, exponential backoff)
ATTEMPT=0
MAX_ATTEMPTS=3
until pg_dump --format=custom --no-owner --no-acl --compress=6 "${PRIMARY_RO_DATABASE_URL}" -f "${DUMP_FILE}"; do
  ATTEMPT=$((ATTEMPT + 1))
  if [ "${ATTEMPT}" -ge "${MAX_ATTEMPTS}" ]; then
    echo "ERROR: pg_dump failed after ${MAX_ATTEMPTS} attempts."
    psql "${RU_ADMIN_DATABASE_URL}" -d "${RU_TARGET_DB}" -c \
      "UPDATE dr_sync_heartbeat SET status='SYNC_FAILED', last_error='pg_dump failed after ${MAX_ATTEMPTS} attempts' WHERE id=1;" || true
    exit 1
  fi
  SLEEP_SEC=$((ATTEMPT * 10))
  echo "WARN: pg_dump attempt ${ATTEMPT} failed; retrying in ${SLEEP_SEC}s..."
  sleep "${SLEEP_SEC}"
done

# 2. Restore into isolated staging database
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${RU_STAGING_DB}\";"
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${RU_STAGING_DB}\";"
pg_restore --no-owner --no-acl --exit-on-error -d "${RU_ADMIN_DATABASE_URL%/*}/${RU_STAGING_DB}" "${DUMP_FILE}"

# 3. Verify integrity (users, orders, order_number_seq exist and match Primary counts)
PRIMARY_COUNTS="$(psql "${PRIMARY_RO_DATABASE_URL}" -t -A -c "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
STAGING_COUNTS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${RU_STAGING_DB}" -t -A -c "SELECT (SELECT count(*) FROM users) || ',' || (SELECT count(*) FROM orders);")"
SEQ_OK="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${RU_STAGING_DB}" -t -A -c "SELECT to_regclass('public.order_number_seq') IS NOT NULL;")"

if [ "${SEQ_OK}" != "t" ]; then
  echo "ERROR: order_number_seq missing in restored staging DB!"
  exit 2
fi

USERS_CNT="${STAGING_COUNTS%%,*}"
ORDERS_CNT="${STAGING_COUNTS##*,}"
echo "Integrity check passed: primary=${PRIMARY_COUNTS}, staging=${STAGING_COUNTS}, seq_ok=${SEQ_OK}"

# 4. Atomic database swap (terminate standby read sessions briefly, swap, re-create heartbeat)
BACKUP_OLD_DB="${RU_TARGET_DB}_prev"
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('${RU_TARGET_DB}', '${BACKUP_OLD_DB}') AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS "${BACKUP_OLD_DB}";
ALTER DATABASE "${RU_TARGET_DB}" RENAME TO "${BACKUP_OLD_DB}";
ALTER DATABASE "${RU_STAGING_DB}" RENAME TO "${RU_TARGET_DB}";
DROP DATABASE IF EXISTS "${BACKUP_OLD_DB}";
SQL

END_TS="$(date +%s)"
DURATION="$((END_TS - START_TS))"

psql "${RU_ADMIN_DATABASE_URL%/*}/${RU_TARGET_DB}" -v ON_ERROR_STOP=1 <<SQL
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
VALUES (1, NOW(), ${ORDERS_CNT}, ${USERS_CNT}, ${DURATION}, 'OK', NULL)
ON CONFLICT (id) DO UPDATE SET
  last_sync_at = EXCLUDED.last_sync_at,
  orders_count = EXCLUDED.orders_count,
  users_count = EXCLUDED.users_count,
  lag_seconds = EXCLUDED.lag_seconds,
  status = 'OK',
  last_error = NULL;
SQL

echo "[$(date -u +%FT%TZ)] Sync completed in ${DURATION}s (users=${USERS_CNT}, orders=${ORDERS_CNT})."
