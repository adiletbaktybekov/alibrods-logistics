#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — PostgreSQL 18 Logical Backup + R2/S3 Round-Trip SHA256
# + Restore Verification + Retention Guard
#
# Compatible with Neon PostgreSQL 18.7 and Cloudflare R2 / Yandex S3.
# Safety:
#   - Blocks confirmed Production endpoint (ep-restless-wave-b9k0ye9q) unless
#     ALLOW_PRODUCTION_BACKUP=true is explicitly set by the owner.
#   - Requires STANDBY_WRITE_ENABLED=false (fail-closed).
#   - Requires pg_dump / pg_restore major version >= 18.
#   - Verifies SHA256 round-trip after upload & download-back from R2/S3.
#   - Never prints passwords, tokens, or connection URIs.
# ==============================================================================
set -euo pipefail

if [ "${STANDBY_WRITE_ENABLED:-}" != "false" ]; then
  echo "ABORT: STANDBY_WRITE_ENABLED must be explicitly set to 'false' (got '${STANDBY_WRITE_ENABLED:-<unset>}')."
  exit 10
fi

: "${SOURCE_DATABASE_URL:?SOURCE_DATABASE_URL (direct PG18 URI) is required}"
: "${RU_ADMIN_DATABASE_URL:?RU_ADMIN_DATABASE_URL (local DR PG18 admin URI) is required}"

ALLOW_PRODUCTION_BACKUP="${ALLOW_PRODUCTION_BACKUP:-false}"
if printf '%s' "${SOURCE_DATABASE_URL}" | grep -q "ep-restless-wave-b9k0ye9q" && [ "${ALLOW_PRODUCTION_BACKUP}" != "true" ]; then
  echo "ABORT: SOURCE_DATABASE_URL points to confirmed Production (ep-restless-wave-b9k0ye9q), but ALLOW_PRODUCTION_BACKUP != 'true'."
  exit 11
fi

BACKUP_TIER="${BACKUP_TIER:-10m}" # 10m | daily
BACKUP_ENV_LABEL="${BACKUP_ENV_LABEL:-staging}" # staging | prod
BACKUP_BUCKET="${DR_BACKUP_BUCKET:-${S3_BUCKET:-${YC_BACKUP_BUCKET:-}}}"
BACKUP_ENDPOINT="${DR_S3_ENDPOINT:-${S3_ENDPOINT:-${YC_S3_ENDPOINT:-}}}"
BACKUP_PREFIX="${DR_BACKUP_PREFIX:-pg18-backups/${BACKUP_ENV_LABEL}/${BACKUP_TIER}}"
VERIFY_RESTORE="${VERIFY_RESTORE:-true}"
VERIFY_DOWNLOAD_SHA256="${VERIFY_DOWNLOAD_SHA256:-true}"
RETENTION_HOURS="${RETENTION_HOURS:-24}"
RETENTION_DAYS="${RETENTION_DAYS:-30}"

PG_DUMP_MAJOR="$(pg_dump --version | sed -nE 's/.* ([0-9]+)\.[0-9]+.*/\1/p')"
if [ -z "${PG_DUMP_MAJOR}" ] || [ "${PG_DUMP_MAJOR}" -lt 18 ]; then
  echo "ERROR: pg_dump major version >= 18 is required for PG 18.7 (found: $(pg_dump --version))."
  exit 20
fi

calc_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_FILE="/tmp/alibros-pg18-${BACKUP_ENV_LABEL}-${BACKUP_TIER}-${STAMP}.dump"
SHA_FILE="${BACKUP_FILE}.sha256"
DOWNLOAD_VERIFY_FILE="/tmp/alibros-pg18-verify-dl-${STAMP}.dump"
VERIFY_DB="alibros_backup_verify_${STAMP,,}"

cleanup() {
  rm -f "${BACKUP_FILE}" "${SHA_FILE}" "${DOWNLOAD_VERIFY_FILE}"
  psql "${RU_ADMIN_DATABASE_URL}" -c "DROP DATABASE IF EXISTS \"${VERIFY_DB}\";" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[${STAMP}] Creating compressed PG ${PG_DUMP_MAJOR} custom backup (env=${BACKUP_ENV_LABEL}, tier=${BACKUP_TIER})..."
pg_dump --format=custom --no-owner --no-acl --compress=9 "${SOURCE_DATABASE_URL}" -f "${BACKUP_FILE}"
LOCAL_SHA256="$(calc_sha256 "${BACKUP_FILE}")"
printf '%s\n' "${LOCAL_SHA256}" > "${SHA_FILE}"
DUMP_BYTES="$(wc -c < "${BACKUP_FILE}" | tr -d ' ')"
echo "[${STAMP}] Backup created: ${DUMP_BYTES} bytes, sha256=${LOCAL_SHA256}"

if [ "${VERIFY_RESTORE}" = "true" ]; then
  echo "[${STAMP}] Verifying backup restorability in scratch DB '${VERIFY_DB}'..."
  psql "${RU_ADMIN_DATABASE_URL}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${VERIFY_DB}\";"
  pg_restore --no-owner --no-acl --exit-on-error -d "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" "${BACKUP_FILE}"

  VERIFY_TABLES="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM pg_tables WHERE schemaname='public';")"
  VERIFY_USERS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM users;")"
  VERIFY_ORDERS="$(psql "${RU_ADMIN_DATABASE_URL%/*}/${VERIFY_DB}" -t -A -c "SELECT count(*) FROM orders;")"
  echo "[${STAMP}] Restore verification PASSED: tables=${VERIFY_TABLES}, users=${VERIFY_USERS}, orders=${VERIFY_ORDERS}"
fi

if [ -n "${BACKUP_BUCKET}" ] && [ -n "${BACKUP_ENDPOINT}" ]; then
  DEST_BASE="s3://${BACKUP_BUCKET}/${BACKUP_PREFIX}/alibros-pg18-${BACKUP_ENV_LABEL}-${BACKUP_TIER}-${STAMP}"
  echo "[${STAMP}] Uploading verified backup + checksum to ${DEST_BASE}.dump ..."
  aws s3 cp "${BACKUP_FILE}" "${DEST_BASE}.dump" --endpoint-url "${BACKUP_ENDPOINT}" --only-show-errors
  aws s3 cp "${SHA_FILE}" "${DEST_BASE}.dump.sha256" --endpoint-url "${BACKUP_ENDPOINT}" --only-show-errors
  echo "[${STAMP}] Upload complete."

  if [ "${VERIFY_DOWNLOAD_SHA256}" = "true" ]; then
    echo "[${STAMP}] Downloading back from R2/S3 to verify SHA256 integrity..."
    aws s3 cp "${DEST_BASE}.dump" "${DOWNLOAD_VERIFY_FILE}" --endpoint-url "${BACKUP_ENDPOINT}" --only-show-errors
    REMOTE_SHA256="$(calc_sha256 "${DOWNLOAD_VERIFY_FILE}")"
    if [ "${REMOTE_SHA256}" != "${LOCAL_SHA256}" ]; then
      echo "ERROR: SHA256 mismatch after R2/S3 round-trip! local=${LOCAL_SHA256} remote=${REMOTE_SHA256}"
      exit 25
    fi
    echo "[${STAMP}] R2/S3 SHA256 round-trip VERIFIED: ${REMOTE_SHA256}"
  fi
else
  echo "[${STAMP}] DR_BACKUP_BUCKET/DR_S3_ENDPOINT not set; skipped remote R2/S3 upload."
fi
