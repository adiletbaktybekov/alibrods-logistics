#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — PostgreSQL 18 Logical Backup + Restore Verification
# Compatible with Production Neon PostgreSQL 18.7 and Cloudflare R2 / Yandex S3.
# Supports both 10-minute incremental-cadence logical backups (tier=10m)
# and daily retention backups (tier=daily).
# ==============================================================================
set -euo pipefail

: "${RU_ADMIN_DATABASE_URL:?RU_ADMIN_DATABASE_URL is required}"
RU_TARGET_DB="${RU_TARGET_DB:-alibros_ru_dr}"
BACKUP_TIER="${BACKUP_TIER:-10m}" # 10m | daily
BACKUP_BUCKET="${DR_BACKUP_BUCKET:-${YC_BACKUP_BUCKET:-${S3_BUCKET:-}}}"
BACKUP_ENDPOINT="${DR_S3_ENDPOINT:-${S3_ENDPOINT:-${YC_S3_ENDPOINT:-https://storage.yandexcloud.net}}}"
BACKUP_PREFIX="${DR_BACKUP_PREFIX:-pg18-backups/${BACKUP_TIER}}"
VERIFY_RESTORE="${VERIFY_RESTORE:-true}"
RETENTION_HOURS="${RETENTION_HOURS:-24}"   # for tier=10m (144 snapshots)
RETENTION_DAYS="${RETENTION_DAYS:-30}"     # for tier=daily (30 snapshots)

# Fail-fast check: require pg_dump / pg_restore >= 18 for PG 18.7 server compatibility
PG_DUMP_MAJOR="$(pg_dump --version | sed -nE 's/.* ([0-9]+)\.[0-9]+.*/\1/p')"
if [ -z "${PG_DUMP_MAJOR}" ] || [ "${PG_DUMP_MAJOR}" -lt 18 ]; then
  echo "ERROR: pg_dump major version >= 18 is required for Production PG 18.7 (found: $(pg_dump --version))."
  exit 20
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_FILE="/tmp/alibros-pg18-${BACKUP_TIER}-${STAMP}.dump"
SHA_FILE="${BACKUP_FILE}.sha256"
VERIFY_DB="alibros_backup_verify_${STAMP,,}"

cleanup() {
  rm -f "${BACKUP_FILE}" "${SHA_FILE}"
  psql "${RU_ADMIN_DATABASE_URL}" -c "DROP DATABASE IF EXISTS \"${VERIFY_DB}\";" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[${STAMP}] Creating compressed PG ${PG_DUMP_MAJOR} custom backup of '${RU_TARGET_DB}' (tier=${BACKUP_TIER})..."
pg_dump --format=custom --no-owner --no-acl --compress=9 "${RU_ADMIN_DATABASE_URL%/*}/${RU_TARGET_DB}" -f "${BACKUP_FILE}"
sha256sum "${BACKUP_FILE}" | awk '{print $1}' > "${SHA_FILE}"
DUMP_BYTES="$(wc -c < "${BACKUP_FILE}" | tr -d ' ')"
echo "[${STAMP}] Backup created: ${DUMP_BYTES} bytes, sha256=$(cat "${SHA_FILE}")"

if [ "${VERIFY_RESTORE}" = "true" ]; then
  echo "[${STAMP}] Verifying backup restorability in scratch DB '${VERIFY_DB}'..."
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${VERIFY_DB}\";"
  pg_restore --no-owner --no-acl --exit-on-error -d "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" "${BACKUP_FILE}"

  VERIFY_USERS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM users;")"
  VERIFY_ORDERS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM orders;")"
  echo "[${STAMP}] Restore verification PASSED: users=${VERIFY_USERS}, orders=${VERIFY_ORDERS}"
fi

if [ -n "${BACKUP_BUCKET}" ]; then
  DEST_BASE="s3://${BACKUP_BUCKET}/${BACKUP_PREFIX}/alibros-pg18-${BACKUP_TIER}-${STAMP}"
  echo "[${STAMP}] Uploading verified backup + checksum to ${DEST_BASE}.dump ..."
  aws s3 cp "${BACKUP_FILE}" "${DEST_BASE}.dump" --endpoint-url "${BACKUP_ENDPOINT}"
  aws s3 cp "${SHA_FILE}" "${DEST_BASE}.dump.sha256" --endpoint-url "${BACKUP_ENDPOINT}"
  echo "[${STAMP}] Upload complete."

  # Retention / rotation guidance: enforce via S3/R2 Lifecycle Rules (recommended)
  #   - pg18-backups/10m/*   -> expire after ${RETENTION_HOURS}h (1-2 days)
  #   - pg18-backups/daily/* -> expire after ${RETENTION_DAYS} days
else
  echo "[${STAMP}] DR_BACKUP_BUCKET/S3_BUCKET not set; skipped remote S3/R2 upload."
fi
