#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Safe Cloudflare R2 Bucket Lifecycle Policy Manager
# ==============================================================================
# Inspects or applies infra/yandex-cloud/db/r2-lifecycle-policy.json to the
# dedicated DR backups bucket (alibros-dr-backups).
#
# Security:
#   - Never accepts credentials as CLI arguments (env vars only).
#   - Never prints Access Keys, Secret Keys, or Account IDs.
#   - NOTE: The VPS backup token (Object Read & Write) intentionally lacks
#     bucket-admin permissions (Get/PutBucketLifecycleConfiguration).
#     Run --apply locally with a short-lived Cloudflare R2 Admin token,
#     or configure the same rules in Cloudflare Dashboard.
#
# Usage:
#   ./configure-r2-lifecycle.sh --dry-run
#   ./configure-r2-lifecycle.sh --check
#   ./configure-r2-lifecycle.sh --apply
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY_FILE="${R2_LIFECYCLE_POLICY_FILE:-${SCRIPT_DIR}/r2-lifecycle-policy.json}"
MODE="${1:---check}"

case "${MODE}" in
  --dry-run|--check|--apply) ;;
  -h|--help)
    echo "Usage: $0 [--dry-run | --check | --apply]"
    exit 0
    ;;
  *)
    echo "ERROR: Unknown option '${MODE}'. Allowed: --dry-run | --check | --apply" >&2
    exit 2
    ;;
esac

if [ ! -f "${POLICY_FILE}" ]; then
  echo "ERROR: Policy file not found: ${POLICY_FILE}" >&2
  exit 3
fi

# Validate JSON structure and expected retention rules
python3 - "${POLICY_FILE}" <<'PY'
import json, sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)

rules = data.get("Rules")
if not isinstance(rules, list) or len(rules) < 4:
    raise SystemExit("ERROR: Policy must contain at least 4 Rules (staging/prod 10m + daily).")

expected = {
    "pg18-backups/staging/10m/": 1,
    "pg18-backups/prod/10m/": 1,
    "pg18-backups/staging/daily/": 30,
    "pg18-backups/prod/daily/": 30,
}
found = {}
for r in rules:
    if r.get("Status") != "Enabled":
        raise SystemExit(f"ERROR: Rule '{r.get('ID')}' is not Enabled.")
    prefix = (r.get("Filter") or {}).get("Prefix")
    days = (r.get("Expiration") or {}).get("Days")
    if prefix in expected and days is not None:
        found[prefix] = days

for p, d in expected.items():
    if found.get(p) != d:
        raise SystemExit(f"ERROR: Expected prefix '{p}' expiration={d}d, got {found.get(p)}.")

print(f"[OK] Validated {len(rules)} lifecycle rule(s) in {path}.")
PY

if [ "${MODE}" = "--dry-run" ]; then
  echo "=== Dry-Run: R2 Lifecycle Policy (${POLICY_FILE}) ==="
  cat "${POLICY_FILE}"
  exit 0
fi

: "${DR_BACKUP_BUCKET:?DR_BACKUP_BUCKET is required (e.g. alibros-dr-backups)}"
: "${DR_S3_ENDPOINT:?DR_S3_ENDPOINT is required (https://<ACCOUNT_ID>.r2.cloudflarestorage.com)}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is required}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is required}"

if [[ ! "${DR_S3_ENDPOINT}" =~ ^https:// ]]; then
  echo "ERROR: DR_S3_ENDPOINT must use https://." >&2
  exit 22
fi
if [[ ! "${DR_BACKUP_BUCKET}" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]]; then
  echo "ERROR: Invalid DR_BACKUP_BUCKET name '${DR_BACKUP_BUCKET}'." >&2
  exit 22
fi

export AWS_REQUEST_CHECKSUM_CALCULATION="${AWS_REQUEST_CHECKSUM_CALCULATION:-when_required}"
export AWS_RESPONSE_CHECKSUM_VALIDATION="${AWS_RESPONSE_CHECKSUM_VALIDATION:-when_required}"
export AWS_EC2_METADATA_DISABLED="true"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-auto}"

handle_aws_error() {
  local err="$1"
  if printf '%s' "${err}" | grep -qi "AccessDenied"; then
    echo "BLOCKED (AccessDenied): Current R2 API token lacks bucket-admin lifecycle permissions." >&2
    echo "This is expected for the least-privilege VPS backup token (Object Read & Write)." >&2
    echo "To configure bucket-level lifecycle rules:" >&2
    echo "  Option A (Recommended): Configure in Cloudflare Dashboard -> R2 -> ${DR_BACKUP_BUCKET} -> Settings -> Object lifecycle rules." >&2
    echo "  Option B: Re-run this script locally with a temporary Admin Read & Write R2 token." >&2
    exit 13
  elif printf '%s' "${err}" | grep -qi "NoSuchLifecycleConfiguration"; then
    echo "[WARN] No bucket-level lifecycle configuration currently set on '${DR_BACKUP_BUCKET}'."
    return 0
  else
    echo "ERROR: R2 API call failed: ${err}" >&2
    exit 1
  fi
}

if [ "${MODE}" = "--check" ]; then
  echo "Checking R2 lifecycle configuration for bucket '${DR_BACKUP_BUCKET}'..."
  set +e
  OUT="$(aws s3api get-bucket-lifecycle-configuration \
    --bucket "${DR_BACKUP_BUCKET}" \
    --endpoint-url "${DR_S3_ENDPOINT}" \
    --output json 2>&1)"
  RC=$?
  set -e
  if [ "${RC}" -ne 0 ]; then
    handle_aws_error "${OUT}"
    exit 4
  fi
  echo "[OK] Active R2 lifecycle configuration:"
  printf '%s\n' "${OUT}"
  exit 0
fi

if [ "${MODE}" = "--apply" ]; then
  echo "Applying R2 lifecycle configuration to bucket '${DR_BACKUP_BUCKET}'..."
  set +e
  OUT="$(aws s3api put-bucket-lifecycle-configuration \
    --bucket "${DR_BACKUP_BUCKET}" \
    --lifecycle-configuration "file://${POLICY_FILE}" \
    --endpoint-url "${DR_S3_ENDPOINT}" 2>&1)"
  RC=$?
  set -e
  if [ "${RC}" -ne 0 ]; then
    handle_aws_error "${OUT}"
  fi
  echo "[OK] Lifecycle policy applied. Verifying..."
  aws s3api get-bucket-lifecycle-configuration \
    --bucket "${DR_BACKUP_BUCKET}" \
    --endpoint-url "${DR_S3_ENDPOINT}" \
    --output json
  echo "[OK] R2 lifecycle policy verified for '${DR_BACKUP_BUCKET}'."
fi
