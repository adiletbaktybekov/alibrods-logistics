#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — PostgreSQL 18 Logical Backup + R2/S3 Round-Trip SHA256
# + Restore Verification + Atomic Lock + Secret-Safe PG Env Passing
#
# Compatible with Neon PostgreSQL 18.7 and Cloudflare R2 / Yandex S3 (AWS CLI v1 & v2).
# Safety:
#   - Blocks confirmed Production endpoint (ep-restless-wave-b9k0ye9q) unless
#     ALLOW_PRODUCTION_BACKUP=true is explicitly set by the owner.
#   - Requires STANDBY_WRITE_ENABLED=false (fail-closed).
#   - Requires pg_dump / pg_restore major version >= 18.
#   - Passes PG credentials via env vars ONLY (never in process argv / ps aux).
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
if printf '%s' "${SOURCE_DATABASE_URL}" | grep -qi "ep-restless-wave-b9k0ye9q" && [ "${ALLOW_PRODUCTION_BACKUP}" != "true" ]; then
  echo "ABORT: SOURCE_DATABASE_URL points to confirmed Production (ep-restless-wave-b9k0ye9q), but ALLOW_PRODUCTION_BACKUP != 'true'."
  exit 11
fi

BACKUP_TIER="${BACKUP_TIER:-10m}"
BACKUP_ENV_LABEL="${BACKUP_ENV_LABEL:-staging}"
if [[ ! "${BACKUP_TIER}" =~ ^(10m|daily)$ ]]; then
  echo "ABORT: Invalid BACKUP_TIER '${BACKUP_TIER}'. Allowed: 10m | daily."
  exit 12
fi
if [[ ! "${BACKUP_ENV_LABEL}" =~ ^(staging|prod)$ ]]; then
  echo "ABORT: Invalid BACKUP_ENV_LABEL '${BACKUP_ENV_LABEL}'. Allowed: staging | prod."
  exit 12
fi

BACKUP_BUCKET="${DR_BACKUP_BUCKET:-${S3_BUCKET:-${YC_BACKUP_BUCKET:-}}}"
BACKUP_ENDPOINT="${DR_S3_ENDPOINT:-${S3_ENDPOINT:-${YC_S3_ENDPOINT:-}}}"
BACKUP_PREFIX="${DR_BACKUP_PREFIX:-pg18-backups/${BACKUP_ENV_LABEL}/${BACKUP_TIER}}"
VERIFY_RESTORE="${VERIFY_RESTORE:-true}"
VERIFY_DOWNLOAD_SHA256="${VERIFY_DOWNLOAD_SHA256:-true}"

# Cloudflare R2 compatibility for AWS CLI v1 and v2 (prevents CRC64NVME rejection & IMDS hang)
export AWS_REQUEST_CHECKSUM_CALCULATION="${AWS_REQUEST_CHECKSUM_CALCULATION:-when_required}"
export AWS_RESPONSE_CHECKSUM_VALIDATION="${AWS_RESPONSE_CHECKSUM_VALIDATION:-when_required}"
export AWS_EC2_METADATA_DISABLED="true"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-auto}"

PG_DUMP_MAJOR="$(pg_dump --version | sed -nE 's/.* ([0-9]+)\.[0-9]+.*/\1/p')"
if [ -z "${PG_DUMP_MAJOR}" ] || [ "${PG_DUMP_MAJOR}" -lt 18 ]; then
  echo "ERROR: pg_dump major version >= 18 is required for PG 18.7 (found: $(pg_dump --version))."
  exit 20
fi

# Kernel flock lock (shared across 10m/daily systemd PrivateTmp units, auto-released on crash/reboot),
# with portable mkdir lock fallback for macOS local runs.
LOCK_DIR=""
if command -v flock >/dev/null 2>&1; then
  LOCK_FILE="${DR_BACKUP_LOCK_FILE:-/tmp/alibros-dr-backup-${BACKUP_ENV_LABEL}.lock}"
  mkdir -p "$(dirname "${LOCK_FILE}")" 2>/dev/null || true
  exec 9>"${LOCK_FILE}"
  if ! flock -n 9; then
    echo "ABORT: Another DR backup process is already running (flock: ${LOCK_FILE})."
    exit 14
  fi
else
  LOCK_DIR="${DR_BACKUP_LOCK_DIR:-/tmp/alibros-dr-backup-${BACKUP_ENV_LABEL}.lock.d}"
  if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
    echo "ABORT: Another DR backup process is already running (lock: ${LOCK_DIR})."
    exit 14
  fi
fi

BACKUP_FILE=""
SHA_FILE=""
DOWNLOAD_VERIFY_FILE=""
VERIFY_DB=""

cleanup() {
  [ -n "${BACKUP_FILE}" ] && rm -f "${BACKUP_FILE}"
  [ -n "${SHA_FILE}" ] && rm -f "${SHA_FILE}"
  [ -n "${DOWNLOAD_VERIFY_FILE}" ] && rm -f "${DOWNLOAD_VERIFY_FILE}"
  if [ -n "${VERIFY_DB}" ]; then
    (
      eval "$(parse_pg_uri_exports RU_ADMIN_DATABASE_URL)" 2>/dev/null || exit 0
      psql -X -c "DROP DATABASE IF EXISTS \"${VERIFY_DB}\";" >/dev/null 2>&1 || true
    )
  fi
  [ -n "${LOCK_DIR}" ] && rmdir "${LOCK_DIR}" 2>/dev/null || true
}
trap cleanup EXIT

parse_pg_uri_exports() {
  local uri_var="$1"
  local db_override="${2:-}"
  python3 - "${uri_var}" "${db_override}" <<'PY'
import os, shlex, sys
from urllib.parse import urlparse, parse_qs, unquote

raw = os.environ.get(sys.argv[1], "")
db_override = sys.argv[2]
u = urlparse(raw)
if u.scheme not in ("postgres", "postgresql") or not u.hostname:
    sys.stderr.write(f"ERROR: Invalid PostgreSQL URI in {sys.argv[1]}\n")
    sys.exit(15)

qs = parse_qs(u.query)
db_name = db_override or u.path.lstrip("/") or "postgres"
sslmode = (qs.get("sslmode") or ["prefer"])[0]

pairs = {
    "PGHOST": u.hostname,
    "PGPORT": str(u.port or 5432),
    "PGDATABASE": db_name,
    "PGUSER": unquote(u.username or ""),
    "PGPASSWORD": unquote(u.password or ""),
    "PGSSLMODE": sslmode,
    "PGCONNECT_TIMEOUT": "15",
}
for k, v in pairs.items():
    print(f"export {k}={shlex.quote(v)}")
PY
}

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
STAMP_LOWER="$(printf '%s' "${STAMP}" | tr '[:upper:]' '[:lower:]')"
VERIFY_DB="alibros_backup_verify_${STAMP_LOWER}"

echo "[${STAMP}] Creating compressed PG ${PG_DUMP_MAJOR} custom backup (env=${BACKUP_ENV_LABEL}, tier=${BACKUP_TIER})..."
(
  eval "$(parse_pg_uri_exports SOURCE_DATABASE_URL)"
  pg_dump --format=custom --no-owner --no-acl --compress=9 -f "${BACKUP_FILE}"
)
LOCAL_SHA256="$(calc_sha256 "${BACKUP_FILE}")"
printf '%s\n' "${LOCAL_SHA256}" > "${SHA_FILE}"
DUMP_BYTES="$(wc -c < "${BACKUP_FILE}" | tr -d ' ')"
echo "[${STAMP}] Backup created: ${DUMP_BYTES} bytes, sha256=${LOCAL_SHA256}"

if [ "${VERIFY_RESTORE}" = "true" ]; then
  echo "[${STAMP}] Verifying backup restorability in scratch DB '${VERIFY_DB}'..."
  (
    eval "$(parse_pg_uri_exports RU_ADMIN_DATABASE_URL)"
    psql -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${VERIFY_DB}\";"
  )
  (
    eval "$(parse_pg_uri_exports RU_ADMIN_DATABASE_URL "${VERIFY_DB}")"
    pg_restore --no-owner --no-acl --exit-on-error -d "${VERIFY_DB}" "${BACKUP_FILE}"
    VERIFY_TABLES="$(psql -X -t -A -c "SELECT count(*) FROM pg_tables WHERE schemaname='public';")"
    VERIFY_USERS="$(psql -X -t -A -c "SELECT count(*) FROM users;")"
    VERIFY_ORDERS="$(psql -X -t -A -c "SELECT count(*) FROM orders;")"
    echo "[${STAMP}] Restore verification PASSED: tables=${VERIFY_TABLES}, users=${VERIFY_USERS}, orders=${VERIFY_ORDERS}"
  )
fi

if [ -n "${BACKUP_BUCKET}" ] && [ -n "${BACKUP_ENDPOINT}" ]; then
  if [[ ! "${BACKUP_ENDPOINT}" =~ ^https:// ]]; then
    echo "ERROR: DR_S3_ENDPOINT must use https://."
    exit 22
  fi
  if [[ ! "${BACKUP_BUCKET}" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]]; then
    echo "ERROR: Invalid DR_BACKUP_BUCKET name '${BACKUP_BUCKET}'."
    exit 22
  fi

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

  # Defense-in-depth retention pruning (complements R2 bucket lifecycle rules; works with Object Read & Write token).
  # Runs ONLY after the new backup is uploaded & verified, and always preserves at least MIN_KEEP_BACKUPS newest dumps.
  RETENTION_PRUNE_ENABLED="${RETENTION_PRUNE_ENABLED:-true}"
  if [ "${RETENTION_PRUNE_ENABLED}" = "true" ]; then
    if [ "${BACKUP_TIER}" = "10m" ]; then
      RETENTION_HOURS="${RETENTION_HOURS_10M:-24}"
    else
      RETENTION_HOURS="${RETENTION_HOURS_DAILY:-720}"
    fi
    MIN_KEEP_BACKUPS="${MIN_KEEP_BACKUPS:-2}"
    LIST_JSON="$(aws s3api list-objects-v2 \
      --bucket "${BACKUP_BUCKET}" \
      --prefix "${BACKUP_PREFIX}/" \
      --endpoint-url "${BACKUP_ENDPOINT}" \
      --output json 2>/dev/null || echo '{}')"
    EXPIRED_KEYS="$(printf '%s' "${LIST_JSON}" | python3 -c '
import datetime, json, sys

retention_hours = int(sys.argv[1])
min_keep = int(sys.argv[2])
data = json.load(sys.stdin)
contents = data.get("Contents") or []
all_keys = {obj["Key"] for obj in contents if "Key" in obj}
dumps = [obj for obj in contents if obj.get("Key", "").endswith(".dump")]
dumps.sort(key=lambda o: o.get("LastModified", ""), reverse=True)

cutoff = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=retention_hours)
to_delete = []
for idx, obj in enumerate(dumps):
    if idx < min_keep:
        continue
    lm_raw = obj.get("LastModified", "")
    if not lm_raw:
        continue
    lm = datetime.datetime.fromisoformat(lm_raw.replace("Z", "+00:00"))
    if lm < cutoff:
        key = obj["Key"]
        to_delete.append(key)
        sha_key = key + ".sha256"
        if sha_key in all_keys:
            to_delete.append(sha_key)

for k in to_delete:
    print(k)
' "${RETENTION_HOURS}" "${MIN_KEEP_BACKUPS}")"
    if [ -n "${EXPIRED_KEYS}" ]; then
      PRUNED_COUNT=0
      while IFS= read -r old_key; do
        [ -z "${old_key}" ] && continue
        aws s3 rm "s3://${BACKUP_BUCKET}/${old_key}" --endpoint-url "${BACKUP_ENDPOINT}" --only-show-errors
        echo "[${STAMP}] Retention pruned (>${RETENTION_HOURS}h): ${old_key}"
        PRUNED_COUNT=$((PRUNED_COUNT + 1))
      done <<< "${EXPIRED_KEYS}"
      echo "[${STAMP}] Retention prune complete: removed ${PRUNED_COUNT} expired object(s) under ${BACKUP_PREFIX}/ (kept >= ${MIN_KEEP_BACKUPS} newest)."
    else
      echo "[${STAMP}] Retention check (${RETENTION_HOURS}h, min_keep=${MIN_KEEP_BACKUPS}): no expired objects under ${BACKUP_PREFIX}/."
    fi
  fi
else
  echo "[${STAMP}] DR_BACKUP_BUCKET/DR_S3_ENDPOINT not set; skipped remote R2/S3 upload."
fi
