#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Restore PostgreSQL 18 Backup from Cloudflare R2 / S3
# ==============================================================================
# Downloads a backup (.dump + .dump.sha256), verifies SHA256 checksum,
# restores into a specified target database on the DR PostgreSQL 18 server,
# and verifies schema & table integrity.
# ==============================================================================
set -euo pipefail

: "${RU_ADMIN_DATABASE_URL:?RU_ADMIN_DATABASE_URL is required}"
: "${DR_BACKUP_BUCKET:?DR_BACKUP_BUCKET is required}"
: "${DR_S3_ENDPOINT:?DR_S3_ENDPOINT is required}"

BACKUP_KEY="${1:-}"
BACKUP_PREFIX="${DR_BACKUP_PREFIX:-pg18-backups/staging/10m}"
TARGET_RESTORE_DB="${TARGET_RESTORE_DB:-alibros_r2_restore_verify}"

PG_RESTORE_MAJOR="$(pg_restore --version | sed -nE 's/.* ([0-9]+)\.[0-9]+.*/\1/p')"
if [ -z "${PG_RESTORE_MAJOR}" ] || [ "${PG_RESTORE_MAJOR}" -lt 18 ]; then
  echo "ERROR: pg_restore major version >= 18 is required (found: $(pg_restore --version))."
  exit 20
fi

calc_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

if [ -z "${BACKUP_KEY}" ]; then
  echo "Finding latest .dump under s3://${DR_BACKUP_BUCKET}/${BACKUP_PREFIX}/ ..."
  BACKUP_KEY="$(aws s3api list-objects-v2 \
    --bucket "${DR_BACKUP_BUCKET}" \
    --prefix "${BACKUP_PREFIX}/" \
    --endpoint-url "${DR_S3_ENDPOINT}" \
    --query "sort_by(Contents[?ends_with(Key, '.dump')], &LastModified)[-1].Key" \
    --output text)"
  if [ -z "${BACKUP_KEY}" ] || [ "${BACKUP_KEY}" = "None" ]; then
    echo "ERROR: No .dump objects found under s3://${DR_BACKUP_BUCKET}/${BACKUP_PREFIX}/"
    exit 21
  fi
fi

LOCAL_DUMP="/tmp/alibros-r2-restore-$$.dump"
LOCAL_SHA="/tmp/alibros-r2-restore-$$.dump.sha256"
trap 'rm -f "${LOCAL_DUMP}" "${LOCAL_SHA}"' EXIT

echo "Downloading s3://${DR_BACKUP_BUCKET}/${BACKUP_KEY} ..."
aws s3 cp "s3://${DR_BACKUP_BUCKET}/${BACKUP_KEY}" "${LOCAL_DUMP}" --endpoint-url "${DR_S3_ENDPOINT}" --only-show-errors
aws s3 cp "s3://${DR_BACKUP_BUCKET}/${BACKUP_KEY}.sha256" "${LOCAL_SHA}" --endpoint-url "${DR_S3_ENDPOINT}" --only-show-errors

EXPECTED_SHA="$(tr -d ' \r\n' < "${LOCAL_SHA}")"
ACTUAL_SHA="$(calc_sha256 "${LOCAL_DUMP}")"
if [ "${ACTUAL_SHA}" != "${EXPECTED_SHA}" ]; then
  echo "ERROR: SHA256 verification FAILED! expected=${EXPECTED_SHA} actual=${ACTUAL_SHA}"
  exit 25
fi
echo "SHA256 verified: ${ACTUAL_SHA}"

echo "Recreating target database '${TARGET_RESTORE_DB}' and restoring..."
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${TARGET_RESTORE_DB}\";"
psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${TARGET_RESTORE_DB}\";"
pg_restore --no-owner --no-acl --exit-on-error -d "${RU_ADMIN_DATABASE_URL%/*}/${TARGET_RESTORE_DB}" "${LOCAL_DUMP}"

echo "Verifying restored database integrity..."
psql "${RU_ADMIN_DATABASE_URL%/*}/${TARGET_RESTORE_DB}" -X -v ON_ERROR_STOP=1 -t -A -c "
  SELECT 'TABLES=' || count(*) FROM pg_tables WHERE schemaname = 'public';
  SELECT 'INDEXES=' || count(*) FROM pg_indexes WHERE schemaname = 'public';
  SELECT 'FKS=' || count(*) FROM information_schema.table_constraints WHERE table_schema = 'public' AND constraint_type = 'FOREIGN KEY';
  SELECT 'USERS=' || (SELECT count(*) FROM users)
      || '|WAREHOUSES=' || (SELECT count(*) FROM warehouses)
      || '|ORDERS=' || (SELECT count(*) FROM orders);
"
echo "R2 restore & integrity check PASSED for '${TARGET_RESTORE_DB}'."
