#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Daily RU PostgreSQL 16 Backup + Restore Verification
# ==============================================================================
# Uploads compressed pg_dump to Yandex Object Storage (S3-compatible) and
# performs an automated restore test into a temporary database to prove backups
# are actually restorable.
# ==============================================================================
set -euo pipefail

: "${RU_ADMIN_DATABASE_URL:?RU_ADMIN_DATABASE_URL is required}"
RU_TARGET_DB="${RU_TARGET_DB:-alibros_ru_dr}"
BACKUP_BUCKET="${YC_BACKUP_BUCKET:-}"
BACKUP_ENDPOINT="${YC_S3_ENDPOINT:-https://storage.yandexcloud.net}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_FILE="/tmp/alibros-ru-backup-${STAMP}.dump"
VERIFY_DB="alibros_backup_verify_${STAMP,,}"
trap 'rm -f "${BACKUP_FILE}"; psql "${RU_ADMIN_DATABASE_URL}" -c "DROP DATABASE IF EXISTS \"${VERIFY_DB}\";" >/dev/null 2>&1 || true' EXIT

echo "[${STAMP}] Creating compressed backup of ${RU_TARGET_DB}..."
pg_dump --format=custom --no-owner --no-acl --compress=9 "${RU_ADMIN_DATABASE_URL%/*}/${RU_TARGET_DB}" -f "${BACKUP_FILE}"

echo "[${STAMP}] Verifying backup restorability in scratch DB '${VERIFY_DB}'..."
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${VERIFY_DB}\";"
pg_restore --no-owner --no-acl --exit-on-error -d "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" "${BACKUP_FILE}"

VERIFY_USERS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM users;")"
VERIFY_ORDERS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM orders;")"
echo "Restore verification PASSED: users=${VERIFY_USERS}, orders=${VERIFY_ORDERS}"

if [ -n "${BACKUP_BUCKET}" ]; then
  echo "Uploading verified backup to s3://${BACKUP_BUCKET}/pg-backups/alibros-ru-${STAMP}.dump..."
  aws s3 cp "${BACKUP_FILE}" "s3://${BACKUP_BUCKET}/pg-backups/alibros-ru-${STAMP}.dump" --endpoint-url "${BACKUP_ENDPOINT}"
  echo "Upload complete."
else
  echo "YC_BACKUP_BUCKET not set; skipped S3 upload (local restore verification passed)."
fi
