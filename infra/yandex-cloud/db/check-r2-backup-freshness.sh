#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Cloudflare R2 Backup Freshness & Integrity Monitor
# ==============================================================================
# Verifies that both 10-minute and daily PG18 backups in Cloudflare R2 are:
#   1. Present under pg18-backups/<BACKUP_ENV_LABEL>/{10m,daily}/
#   2. Accompanied by a matching non-empty .dump.sha256 sidecar
#   3. Above minimum dump size (MIN_DUMP_BYTES, default 1024 bytes)
#   4. Fresh within configured SLA windows:
#        - 10m tier:   MAX_AGE_10M_MINUTES (default 30 min)
#        - daily tier: MAX_AGE_DAILY_HOURS (default 26 hours)
#
# Exit codes:
#   0 = All monitored tiers are fresh and valid
#   1 = One or more tiers are stale, missing, or invalid (triggers systemd OnFailure)
# ==============================================================================
set -euo pipefail

: "${DR_BACKUP_BUCKET:?DR_BACKUP_BUCKET is required}"
: "${DR_S3_ENDPOINT:?DR_S3_ENDPOINT is required}"

BACKUP_ENV_LABEL="${BACKUP_ENV_LABEL:-staging}"
if [[ ! "${BACKUP_ENV_LABEL}" =~ ^(staging|prod)$ ]]; then
  echo "ERROR: Invalid BACKUP_ENV_LABEL '${BACKUP_ENV_LABEL}'. Allowed: staging | prod." >&2
  exit 12
fi
if [[ ! "${DR_S3_ENDPOINT}" =~ ^https:// ]]; then
  echo "ERROR: DR_S3_ENDPOINT must use https://." >&2
  exit 22
fi

MAX_AGE_10M_MINUTES="${MAX_AGE_10M_MINUTES:-30}"
MAX_AGE_DAILY_HOURS="${MAX_AGE_DAILY_HOURS:-26}"
MIN_DUMP_BYTES="${MIN_DUMP_BYTES:-1024}"

export AWS_REQUEST_CHECKSUM_CALCULATION="${AWS_REQUEST_CHECKSUM_CALCULATION:-when_required}"
export AWS_RESPONSE_CHECKSUM_VALIDATION="${AWS_RESPONSE_CHECKSUM_VALIDATION:-when_required}"
export AWS_EC2_METADATA_DISABLED="true"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-auto}"

PREFIX_10M="pg18-backups/${BACKUP_ENV_LABEL}/10m/"
PREFIX_DAILY="pg18-backups/${BACKUP_ENV_LABEL}/daily/"

LIST_10M="$(aws s3api list-objects-v2 \
  --bucket "${DR_BACKUP_BUCKET}" \
  --prefix "${PREFIX_10M}" \
  --endpoint-url "${DR_S3_ENDPOINT}" \
  --output json)"

LIST_DAILY="$(aws s3api list-objects-v2 \
  --bucket "${DR_BACKUP_BUCKET}" \
  --prefix "${PREFIX_DAILY}" \
  --endpoint-url "${DR_S3_ENDPOINT}" \
  --output json)"

python3 - "${BACKUP_ENV_LABEL}" "${MAX_AGE_10M_MINUTES}" "${MAX_AGE_DAILY_HOURS}" "${MIN_DUMP_BYTES}" <<'PY' \
  3<<< "${LIST_10M}" 4<<< "${LIST_DAILY}"
import datetime, json, os, sys

env_label = sys.argv[1]
max_10m_min = float(sys.argv[2])
max_daily_hr = float(sys.argv[3])
min_bytes = int(sys.argv[4])

with os.fdopen(3, "r", encoding="utf-8") as f3:
    data_10m = json.load(f3)
with os.fdopen(4, "r", encoding="utf-8") as f4:
    data_daily = json.load(f4)

now = datetime.datetime.now(datetime.timezone.utc)

def evaluate_tier(tier_name, data, max_age_seconds):
    contents = data.get("Contents") or []
    by_key = {o["Key"]: o for o in contents if "Key" in o}
    dumps = [o for o in contents if o.get("Key", "").endswith(".dump")]
    if not dumps:
        return {
            "tier": tier_name,
            "ok": False,
            "reason": "NO_DUMPS_FOUND",
            "count": 0,
        }
    dumps.sort(key=lambda o: o.get("LastModified", ""), reverse=True)
    latest = dumps[0]
    key = latest["Key"]
    size = int(latest.get("Size", 0))
    lm_raw = latest.get("LastModified", "")
    lm = datetime.datetime.fromisoformat(lm_raw.replace("Z", "+00:00"))
    age_sec = max(0.0, (now - lm).total_seconds())
    sha_obj = by_key.get(key + ".sha256")
    has_sha = sha_obj is not None and int(sha_obj.get("Size", 0)) >= 64

    reasons = []
    if size < min_bytes:
        reasons.append(f"SIZE_TOO_SMALL({size}<{min_bytes})")
    if not has_sha:
        reasons.append("MISSING_OR_INVALID_SHA256")
    if age_sec > max_age_seconds:
        reasons.append(f"STALE(age={round(age_sec/60, 1)}m>max={round(max_age_seconds/60, 1)}m)")

    return {
        "tier": tier_name,
        "ok": len(reasons) == 0,
        "reason": "OK" if not reasons else "; ".join(reasons),
        "latest_key": key,
        "size_bytes": size,
        "sha256_present": has_sha,
        "last_modified_utc": lm.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "age_minutes": round(age_sec / 60.0, 2),
        "max_age_minutes": round(max_age_seconds / 60.0, 2),
        "dump_count": len(dumps),
    }

res_10m = evaluate_tier("10m", data_10m, max_10m_min * 60.0)
res_daily = evaluate_tier("daily", data_daily, max_daily_hr * 3600.0)
overall_ok = res_10m["ok"] and res_daily["ok"]

summary = {
    "timestamp_utc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
    "env": env_label,
    "status": "HEALTHY" if overall_ok else "ALERT",
    "tiers": {
        "10m": res_10m,
        "daily": res_daily,
    },
}

print(f"[{summary['timestamp_utc']}] DR Backup Freshness ({env_label}): {summary['status']}")
for t in (res_10m, res_daily):
    mark = "PASS" if t["ok"] else "FAIL"
    print(
        f"  [{mark}] tier={t['tier']} age={t.get('age_minutes', 'n/a')}m "
        f"(max={t.get('max_age_minutes', 'n/a')}m) size={t.get('size_bytes', 0)}B "
        f"sha256={t.get('sha256_present', False)} count={t.get('dump_count', 0)} "
        f"reason={t['reason']}"
    )
print("FRESHNESS_JSON=" + json.dumps(summary, separators=(",", ":")))

sys.exit(0 if overall_ok else 1)
PY
