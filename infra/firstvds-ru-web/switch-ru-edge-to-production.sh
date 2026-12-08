#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Hardened Atomic Production Switch with Auto-Rollback
# Target: FirstVDS RU Edge (141.133.190.68, https://ru.alibros.ru)
# ==============================================================================
# Security & Reliability Properties:
#   - ZERO `source` and ZERO `eval` on env files (pure Python parser + allowlist).
#   - Rejects symlinks, non-0600 candidate files, duplicate keys, unknown keys.
#   - ZERO secrets in process argv (Python urllib/env passing only) or stdout/stderr.
#   - Verifiable SHA-256 backup of Staging app.env before atomic mv -f swap.
#   - Signal traps (INT, TERM, HUP) + EXIT cleanup; any failure after swap
#     triggers rollback with `set +e`, SHA-256 verification, and distinct exit
#     codes (20 = rollback succeeded, 99 = rollback itself failed).
#   - Never modifies /etc/alibros-dr/backup.env or DR timers.
#
# Usage:
#   ./switch-ru-edge-to-production.sh --dry-run /etc/alibros-web/prod-candidate.env
#   sudo ./switch-ru-edge-to-production.sh --apply /etc/alibros-web/prod-candidate.env --i-have-owner-approval
# ==============================================================================
set -euo pipefail
umask 027

MODE="${1:-}"
CANDIDATE_ENV="${2:-}"
APPROVAL_FLAG="${3:-}"

LIVE_ENV="${LIVE_APP_ENV:-/etc/alibros-web/app.env}"
DR_ENV="${DR_BACKUP_ENV:-/etc/alibros-dr/backup.env}"
HEALTH_LOCAL_URL="${SWITCH_HEALTH_LOCAL_URL:-http://127.0.0.1:3000/api/health}"
HEALTH_HTTPS_URL="${SWITCH_HEALTH_HTTPS_URL:-https://ru.alibros.ru/api/health}"
AUTH_HTTPS_URL="${SWITCH_AUTH_HTTPS_URL:-https://ru.alibros.ru/api/auth/login}"
SECURITY_AUDIT_BIN="${SWITCH_SECURITY_AUDIT_BIN:-/usr/local/bin/alibros-verify-dr-vm-security.sh}"
SERVICE_USER="${SWITCH_SERVICE_USER:-alibros}"
READY_POLL_INTERVAL="${SWITCH_READY_POLL_INTERVAL:-2}"
READY_POLL_ATTEMPTS="${SWITCH_READY_POLL_ATTEMPTS:-10}"

EXPECTED_PROD_HOST="ep-restless-wave-b9k0ye9q-pooler.c-7.eu-central-1.aws.neon.tech"
EXPECTED_PROD_DIRECT_HOST="ep-restless-wave-b9k0ye9q.c-7.eu-central-1.aws.neon.tech"
EXPECTED_PROD_PROJECT_ID="wild-sea-86447159"
EXPECTED_PROD_BRANCH_ID="br-snowy-violet-b93o61cs"
EXPECTED_STAGING_HOST_PART="ep-soft-silence-bgbl1fpn"

SWITCH_APPLIED=0
ROLLBACK_DONE=0
BACKUP_FILE=""
ORIG_SHA=""
STAGING_NEXT_FILE="${LIVE_ENV}.next"
ROLLBACK_TMP_FILE="${LIVE_ENV}.rollback.tmp"

usage() {
  echo "Usage:"
  echo "  $0 --dry-run <candidate_env_file>"
  echo "  sudo $0 --apply <candidate_env_file> --i-have-owner-approval"
}

calc_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

cleanup_tmp() {
  rm -f "${STAGING_NEXT_FILE}" "${ROLLBACK_TMP_FILE}" 2>/dev/null || true
}

rollback_to_staging() {
  local reason="$1"
  if [ "${ROLLBACK_DONE}" -eq 1 ]; then
    return 0
  fi
  ROLLBACK_DONE=1
  set +e

  echo "" >&2
  echo "!!! CRITICAL GATE FAILED: ${reason} !!!" >&2
  echo "=== AUTOMATIC ROLLBACK TO STAGING ===" >&2

  local rb_ok=1
  if [ -z "${BACKUP_FILE}" ] || [ ! -f "${BACKUP_FILE}" ]; then
    echo "[ROLLBACK ERROR] Backup file missing: ${BACKUP_FILE}" >&2
    rb_ok=0
  else
    cp -p "${BACKUP_FILE}" "${ROLLBACK_TMP_FILE}" || rb_ok=0
    chmod 0640 "${ROLLBACK_TMP_FILE}" || rb_ok=0
    if [ "$(id -u)" -eq 0 ] && id -u "${SERVICE_USER}" >/dev/null 2>&1; then
      chown "root:${SERVICE_USER}" "${ROLLBACK_TMP_FILE}" || rb_ok=0
    fi
    mv -f "${ROLLBACK_TMP_FILE}" "${LIVE_ENV}" || rb_ok=0

    # Verify restored file SHA-256 matches original Staging app.env
    local restored_sha
    restored_sha="$(calc_sha256 "${LIVE_ENV}" 2>/dev/null || echo '')"
    if [ -z "${restored_sha}" ] || [ "${restored_sha}" != "${ORIG_SHA}" ]; then
      echo "[ROLLBACK ERROR] Restored app.env SHA-256 mismatch!" >&2
      rb_ok=0
    else
      echo "[ROLLBACK] Restored app.env SHA-256 verified (${restored_sha:0:16}...)." >&2
    fi
  fi

  systemctl restart alibros-web.service || rb_ok=0
  sleep "${READY_POLL_INTERVAL}"

  local rb_active rb_host rb_health
  rb_active="$(systemctl is-active alibros-web.service 2>/dev/null || echo failed)"
  rb_host="$(python3 - "${LIVE_ENV}" <<'PY' 2>/dev/null || echo ''
import sys
from urllib.parse import urlparse
for raw in open(sys.argv[1], 'r', encoding='utf-8'):
    s = raw.strip()
    if s.startswith('DATABASE_URL='):
        v = s.split('=', 1)[1].strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
            v = v[1:-1]
        print(urlparse(v).hostname or '')
        break
PY
)"
  rb_health="$(curl -sS --http2 --max-time 10 "${HEALTH_HTTPS_URL}" 2>/dev/null || echo '{}')"
  echo "[ROLLBACK] service=${rb_active}, db_host=${rb_host}" >&2

  cleanup_tmp

  if [ "${rb_ok}" -eq 1 ] && [ "${rb_active}" = "active" ] && [[ "${rb_host}" == *"${EXPECTED_STAGING_HOST_PART}"* ]] && printf '%s' "${rb_health}" | grep -q '"status":"healthy"'; then
    echo "[ROLLBACK PASS] FirstVDS safely restored to Staging (${rb_host}) and healthy." >&2
    exit 20
  else
    echo "[ROLLBACK CRITICAL FAILURE] Manual intervention required! service=${rb_active} host=${rb_host}" >&2
    exit 99
  fi
}

on_signal() {
  local sig="$1"
  if [ "${SWITCH_APPLIED}" -eq 1 ] && [ "${ROLLBACK_DONE}" -eq 0 ]; then
    rollback_to_staging "Interrupted by signal ${sig}"
  fi
  cleanup_tmp
  exit 130
}

trap 'cleanup_tmp' EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

if [[ "${MODE}" != "--dry-run" && "${MODE}" != "--apply" ]] || [ -z "${CANDIDATE_ENV}" ]; then
  usage >&2
  exit 2
fi

if [ "${MODE}" = "--apply" ]; then
  if [ "${APPROVAL_FLAG}" != "--i-have-owner-approval" ]; then
    echo "ABORT: --apply requires explicit --i-have-owner-approval flag." >&2
    exit 10
  fi
  if [ "${ALLOW_NON_ROOT_FOR_TESTS:-0}" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "ABORT: --apply must be run as root (sudo)." >&2
    exit 1
  fi
fi

# Reject missing file or symlink
if [ -L "${CANDIDATE_ENV}" ]; then
  echo "ERROR: Candidate env file must NOT be a symlink: ${CANDIDATE_ENV}" >&2
  exit 3
fi
if [ ! -f "${CANDIDATE_ENV}" ]; then
  echo "ERROR: Candidate env file not found: ${CANDIDATE_ENV}" >&2
  exit 3
fi

# ------------------------------------------------------------------------------
# Step 1: Pre-flight validation of candidate app.env (pure Python, NO source/eval)
# ------------------------------------------------------------------------------
echo "=== Step 1: Pre-flight Validation of Candidate Env ==="
python3 - "${CANDIDATE_ENV}" "${EXPECTED_PROD_HOST}" "${EXPECTED_PROD_DIRECT_HOST}" "${MODE}" "${ALLOW_NON_ROOT_FOR_TESTS:-0}" <<'PY'
import os, re, stat, sys
from urllib.parse import urlparse, parse_qs

path, exp_pooler, exp_direct, mode, allow_non_root = sys.argv[1:6]

# 1. File permissions & ownership check
st = os.lstat(path)
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    raise SystemExit("FAIL: Candidate env must be a regular file (not symlink).")
perms = stat.S_IMODE(st.st_mode)
if perms != 0o600:
    raise SystemExit(f"FAIL: Candidate env permissions must be 0600 (got {oct(perms)}).")
if mode == '--apply' and allow_non_root != '1' and st.st_uid != 0:
    raise SystemExit(f"FAIL: Candidate env must be owned by root (got uid={st.st_uid}).")

# 2. Strict KEY=VALUE parsing: no duplicates, no unknown keys, no NUL/CR, strict quoting
required_keys = {
    'NODE_ENV', 'APP_REGION', 'HOSTNAME', 'PORT', 'NEXT_PUBLIC_APP_URL', 'JWT_EXPIRES_IN',
    'DATABASE_URL', 'DIRECT_URL', 'JWT_SECRET',
    'S3_ENDPOINT', 'S3_BUCKET', 'S3_REGION', 'S3_ACCESS_KEY_ID', 'S3_SECRET_ACCESS_KEY',
    'TELEGRAM_RELAY_URL', 'TELEGRAM_RELAY_SECRET',
    'TELEGRAM_ENABLE_GROUP_NOTIFICATIONS', 'TELEGRAM_MANAGER_GROUP_CHAT_ID',
}
optional_keys = {'CRON_SECRET', 'TELEGRAM_MANAGER_GROUP_TOPIC_ID'}
allowed_keys = required_keys | optional_keys

raw_bytes = open(path, 'rb').read()
if b'\x00' in raw_bytes:
    raise SystemExit("FAIL: Candidate env contains NUL byte.")
if b'\r' in raw_bytes:
    raise SystemExit("FAIL: Candidate env contains CR (\\r) line endings; convert to LF.")

env = {}
line_re = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)=(.*)$')
for idx, raw in enumerate(raw_bytes.decode('utf-8').split('\n'), 1):
    s = raw.strip()
    if not s or s.startswith('#'):
        continue
    m = line_re.match(s)
    if not m:
        raise SystemExit(f"FAIL: Invalid env syntax on line {idx} (expected KEY=VALUE).")
    k, v = m.group(1), m.group(2)
    if k in env:
        raise SystemExit(f"FAIL: Duplicate key '{k}' on line {idx}.")
    if k not in allowed_keys:
        raise SystemExit(f"FAIL: Unknown or forbidden variable '{k}' on line {idx} (not in allowlist).")
    v_stripped = v.strip()
    if not v_stripped:
        raise SystemExit(f"FAIL: Empty value for '{k}' on line {idx}.")
    if v_stripped[0] in ('"', "'"):
        q = v_stripped[0]
        if len(v_stripped) < 2 or v_stripped[-1] != q:
            raise SystemExit(f"FAIL: Unclosed quote for '{k}' on line {idx}.")
        inner = v_stripped[1:-1]
        if q in inner.replace(f'\\{q}', ''):
            raise SystemExit(f"FAIL: Unescaped quote inside value for '{k}' on line {idx}.")
        val = inner
    else:
        if any(ch in v_stripped for ch in (' ', '\t', '"', "'", ';', '`', '$')):
            raise SystemExit(f"FAIL: Unquoted whitespace or shell metacharacter in '{k}' on line {idx}.")
        val = v_stripped
    env[k] = val

missing = sorted(required_keys - set(env.keys()))
if missing:
    raise SystemExit(f"FAIL: Missing required Production variables: {', '.join(missing)}")

# 3. Strict non-secret value & safety invariants
if env['NODE_ENV'] != 'production':
    raise SystemExit(f"FAIL: NODE_ENV must be 'production' (got {env['NODE_ENV']})")
if env['APP_REGION'] != 'ru-mirror':
    raise SystemExit(f"FAIL: APP_REGION must be 'ru-mirror' for Active-Active (got {env['APP_REGION']})")
if env['HOSTNAME'] != '127.0.0.1':
    raise SystemExit(f"FAIL: HOSTNAME must be '127.0.0.1' (got {env['HOSTNAME']})")
if env['PORT'] != '3000':
    raise SystemExit(f"FAIL: PORT must be '3000' (got {env['PORT']})")
if env['NEXT_PUBLIC_APP_URL'] != 'https://ru.alibros.ru':
    raise SystemExit("FAIL: NEXT_PUBLIC_APP_URL must be https://ru.alibros.ru")
if env['TELEGRAM_ENABLE_GROUP_NOTIFICATIONS'] not in ('true', 'false'):
    raise SystemExit("FAIL: TELEGRAM_ENABLE_GROUP_NOTIFICATIONS must be 'true' or 'false'")

# 4. Production DB URLs (never print URIs or credentials)
u_db = urlparse(env['DATABASE_URL'])
qs_db = parse_qs(u_db.query)
if u_db.scheme not in ('postgres', 'postgresql'):
    raise SystemExit("FAIL: DATABASE_URL must use postgresql:// scheme")
if u_db.hostname != exp_pooler:
    raise SystemExit(f"FAIL: DATABASE_URL host must be {exp_pooler} (got {u_db.hostname})")
if u_db.path.lstrip('/') != 'neondb':
    raise SystemExit(f"FAIL: DATABASE_URL db must be 'neondb' (got {u_db.path.lstrip('/')})")
if (qs_db.get('sslmode') or [''])[0] != 'require':
    raise SystemExit("FAIL: DATABASE_URL must enforce sslmode=require")

u_dir = urlparse(env['DIRECT_URL'])
if u_dir.scheme not in ('postgres', 'postgresql') or u_dir.hostname != exp_direct or u_dir.path.lstrip('/') != 'neondb':
    raise SystemExit(f"FAIL: DIRECT_URL must point to {exp_direct}/neondb")

# 5. Secret length checks (never print values)
if len(env['JWT_SECRET']) < 32:
    raise SystemExit(f"FAIL: JWT_SECRET too short (len={len(env['JWT_SECRET'])}, need >=32)")
if 'CRON_SECRET' in env and len(env['CRON_SECRET']) < 16:
    raise SystemExit(f"FAIL: CRON_SECRET too short (len={len(env['CRON_SECRET'])}, need >=16)")
if len(env['TELEGRAM_RELAY_SECRET']) < 24:
    raise SystemExit(f"FAIL: TELEGRAM_RELAY_SECRET too short (len={len(env['TELEGRAM_RELAY_SECRET'])}, need >=24)")

# 6. R2 & Relay invariants
if not (env['S3_ENDPOINT'].startswith('https://') and env['S3_ENDPOINT'].endswith('.r2.cloudflarestorage.com')):
    raise SystemExit("FAIL: S3_ENDPOINT must be https://<ACCOUNT_ID>.r2.cloudflarestorage.com")
if env['S3_BUCKET'] != 'alibros-logistics-files':
    raise SystemExit(f"FAIL: S3_BUCKET must be 'alibros-logistics-files' (got {env['S3_BUCKET']})")
if env['S3_REGION'] != 'auto':
    raise SystemExit(f"FAIL: S3_REGION must be 'auto' (got {env['S3_REGION']})")
if env['TELEGRAM_RELAY_URL'] != 'https://www.alibros.ru/api/internal/telegram-relay':
    raise SystemExit("FAIL: TELEGRAM_RELAY_URL must be https://www.alibros.ru/api/internal/telegram-relay")

print(f"[PASS] Candidate env validated ({len(env)} allowlisted vars, mode 0600): host={u_db.hostname}, db=neondb, region=ru-mirror, bucket={env['S3_BUCKET']}.")
PY

if [ "${MODE}" = "--dry-run" ]; then
  echo "[PASS] Dry-run complete. No files modified and no services restarted."
  exit 0
fi

# Verify DR backup.env is untouched before switch
if [ -f "${DR_ENV}" ]; then
  grep -Eq '^ALLOW_PRODUCTION_BACKUP=false$' "${DR_ENV}" || { echo "FAIL: DR backup.env has ALLOW_PRODUCTION_BACKUP != false" >&2; exit 11; }
  grep -Eq '^STANDBY_WRITE_ENABLED=false$' "${DR_ENV}" || { echo "FAIL: DR backup.env has STANDBY_WRITE_ENABLED != false" >&2; exit 11; }
  echo "[PASS] DR backup.env verified untouched (ALLOW_PRODUCTION_BACKUP=false, STANDBY_WRITE_ENABLED=false)."
fi

# ------------------------------------------------------------------------------
# Step 2: Create SHA-256 verifiable backup of current Staging app.env
# ------------------------------------------------------------------------------
echo "=== Step 2: Verifiable Backup of Current Staging app.env ==="
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_FILE="${LIVE_ENV}.staging.bak.${STAMP}"
LATEST_BACKUP="${LIVE_ENV}.staging.bak"

ORIG_SHA="$(calc_sha256 "${LIVE_ENV}")"
cp -p "${LIVE_ENV}" "${BACKUP_FILE}"
cp -p "${LIVE_ENV}" "${LATEST_BACKUP}"
chmod 0640 "${BACKUP_FILE}" "${LATEST_BACKUP}"
if [ "$(id -u)" -eq 0 ] && id -u "${SERVICE_USER}" >/dev/null 2>&1; then
  chown "root:${SERVICE_USER}" "${BACKUP_FILE}" "${LATEST_BACKUP}"
fi
BAK_SHA="$(calc_sha256 "${BACKUP_FILE}")"

if [ "${ORIG_SHA}" != "${BAK_SHA}" ]; then
  echo "FAIL: Backup SHA-256 mismatch!" >&2
  exit 12
fi
echo "[PASS] Backup created & verified: ${BACKUP_FILE} (sha256=${BAK_SHA:0:16}...)"

# ------------------------------------------------------------------------------
# Step 3: Atomic Replacement of LIVE_ENV & Service Restart
# ------------------------------------------------------------------------------
echo "=== Step 3: Atomic Replacement & Service Restart ==="
cp "${CANDIDATE_ENV}" "${STAGING_NEXT_FILE}"
chmod 0640 "${STAGING_NEXT_FILE}"
if [ "$(id -u)" -eq 0 ] && id -u "${SERVICE_USER}" >/dev/null 2>&1; then
  chown "root:${SERVICE_USER}" "${STAGING_NEXT_FILE}"
fi

# Atomic rename on same filesystem; from this point onward, ANY failure triggers rollback
mv -f "${STAGING_NEXT_FILE}" "${LIVE_ENV}"
SWITCH_APPLIED=1

systemctl restart alibros-web.service &
RESTART_PID=$!
wait "${RESTART_PID}" || rollback_to_staging "systemctl restart alibros-web.service failed"

READY=0
for _ in $(seq 1 "${READY_POLL_ATTEMPTS}"); do
  sleep "${READY_POLL_INTERVAL}"
  if systemctl is-active --quiet alibros-web.service && curl -sS --max-time 5 "${HEALTH_LOCAL_URL}" >/dev/null 2>&1; then
    READY=1
    break
  fi
done
[ "${READY}" -eq 1 ] || rollback_to_staging "alibros-web.service did not become ready within timeout"
echo "[PASS] Gate 1: alibros-web.service active and listening."

# ------------------------------------------------------------------------------
# Step 4: Running 7 Critical Verification Gates (NO source/eval, NO secrets in argv)
# ------------------------------------------------------------------------------
echo "=== Step 4: Running 7 Critical Verification Gates ==="

# Gate 2: HTTPS /api/health + Active-Active fencing + fresh restart uptimeSeconds <= 60
HEALTH_JSON="$(curl -sS --http2 --max-time 15 "${HEALTH_HTTPS_URL}" || echo '{}')"
python3 - "${HEALTH_JSON}" <<'PY' || rollback_to_staging "HTTPS /api/health, uptimeSeconds, or Active-Active fencing check failed"
import json, sys
d = json.loads(sys.argv[1])
assert d.get("status") == "healthy", f"status={d.get('status')}"
assert (d.get("services") or {}).get("database") == "connected", f"db={d.get('services')}"
assert d.get("region") == "ru-mirror", f"region={d.get('region')}"
uptime = d.get("uptimeSeconds")
assert isinstance(uptime, (int, float)) and 0 <= uptime <= 60, f"uptimeSeconds={uptime} (expected fresh restart <=60s)"
f = d.get("fencing") or {}
assert f.get("isFenced") is False, f"isFenced={f.get('isFenced')}"
assert f.get("writeAllowed") is True, f"writeAllowed={f.get('writeAllowed')}"
assert f.get("state") == "PRIMARY_ACTIVE", f"state={f.get('state')}"
print(f"[PASS] Gate 2: HTTPS /api/health OK (region={d['region']}, db=connected, state={f['state']}, uptime={uptime}s, mem={d.get('performance',{}).get('memoryUsageMb')}MB)")
PY

# Gate 3: Read-only Production DB identity + explicit required core tables (parsed via Python, NO source)
python3 - "${LIVE_ENV}" "${EXPECTED_PROD_PROJECT_ID}" "${EXPECTED_PROD_BRANCH_ID}" <<'PY' || rollback_to_staging "Production DB identity/tables verification failed"
import os, subprocess, sys
from urllib.parse import urlparse, parse_qs, unquote

live_path, exp_proj, exp_br = sys.argv[1:4]
cfg = {}
for raw in open(live_path, 'r', encoding='utf-8'):
    s = raw.strip()
    if not s or s.startswith('#') or '=' not in s: continue
    k, v = s.split('=', 1)
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    cfg[k.strip()] = v

u = urlparse(cfg['DATABASE_URL'])
qs = parse_qs(u.query)
env = os.environ.copy()
env.update({
    'PGHOST': u.hostname or '',
    'PGPORT': str(u.port or 5432),
    'PGDATABASE': u.path.lstrip('/') or 'neondb',
    'PGUSER': unquote(u.username or ''),
    'PGPASSWORD': unquote(u.password or ''),
    'PGSSLMODE': (qs.get('sslmode') or ['require'])[0],
    'PGCONNECT_TIMEOUT': '15',
    'PGOPTIONS': '-c default_transaction_read_only=on',
})
sql = """
SELECT current_database()
  || '|' || COALESCE(current_setting('neon.project_id', true), '')
  || '|' || COALESCE(current_setting('neon.branch_id', true), '')
  || '|' || (SELECT count(*) FROM pg_tables WHERE schemaname='public')
  || '|' || EXISTS(SELECT 1 FROM pg_sequences WHERE schemaname='public' AND sequencename='order_number_seq')
  || '|' || COALESCE((SELECT string_agg(tablename, ',' ORDER BY tablename) FROM pg_tables WHERE schemaname='public'), '');
"""
out = subprocess.check_output(['psql', '-X', '-v', 'ON_ERROR_STOP=1', '-t', '-A', '-c', sql], env=env, text=True).strip()
parts = out.split('|')
if len(parts) != 6:
    raise SystemExit("FAIL: Unexpected DB query output format")
db, proj, br, tbls, has_seq, tbl_list = parts
present = set(t for t in tbl_list.split(',') if t)
required_tables = {
    '_prisma_migrations', 'users', 'orders', 'warehouses', 'client_profiles',
    'driver_profiles', 'manager_profiles', 'order_photos', 'idempotency_keys', 'rate_limit_entries',
}
missing_tables = sorted(required_tables - present)
assert db == 'neondb', f"db={db}"
assert proj == exp_proj, f"project={proj}"
assert br == exp_br, f"branch={br}"
assert int(tbls) >= 23, f"tables={tbls}"
assert has_seq in ('t', 'true'), f"order_number_seq={has_seq}"
assert not missing_tables, f"missing_tables={missing_tables}"
print(f"[PASS] Gate 3: Production DB identity verified (db={db}, project={proj}, branch={br}, tables={tbls}, core_tables=OK, order_number_seq=true)")
PY

# Gate 4: Auth endpoint sanity (non-500 on invalid probe; confirms auth pipeline healthy)
AUTH_CODE="$(curl -sS --http2 --max-time 10 -o /dev/null -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data '{"login":"+996000000000","password":"invalid-probe"}' \
  "${AUTH_HTTPS_URL}" || echo 000)"
if [[ "${AUTH_CODE}" != "400" && "${AUTH_CODE}" != "401" ]]; then
  rollback_to_staging "Auth endpoint returned unexpected HTTP ${AUTH_CODE} (expected 400/401)"
fi
echo "[PASS] Gate 4: Auth endpoint healthy (HTTP ${AUTH_CODE} on invalid probe, 0 server errors)."

# Gate 5: Telegram Relay read-only getMe via Python urllib (ZERO secrets in argv, 0 messages sent)
python3 - "${LIVE_ENV}" <<'PY' || rollback_to_staging "Telegram Relay read-only getMe failed"
import json, os, sys, time, urllib.request, urllib.error

cfg = {}
for raw in open(sys.argv[1], 'r', encoding='utf-8'):
    s = raw.strip()
    if not s or s.startswith('#') or '=' not in s: continue
    k, v = s.split('=', 1)
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    cfg[k.strip()] = v

url = os.environ.get('SWITCH_TELEGRAM_RELAY_URL_OVERRIDE') or cfg['TELEGRAM_RELAY_URL']
secret = cfg['TELEGRAM_RELAY_SECRET']
now_ms = str(int(time.time() * 1000))
body = json.dumps({"bot": "manager", "method": "getMe", "params": {}}).encode('utf-8')
req = urllib.request.Request(
    url,
    data=body,
    method='POST',
    headers={
        'Content-Type': 'application/json',
        'Authorization': f'Bearer {secret}',
        'X-Relay-Timestamp': now_ms,
    },
)
with urllib.request.urlopen(req, timeout=15) as resp:
    code = resp.status
    data = json.loads(resp.read().decode('utf-8'))
if code != 200 or data.get('ok') is not True:
    raise SystemExit(f"FAIL: Telegram Relay returned HTTP {code}")
print("[PASS] Gate 5: Telegram Relay read-only getMe verified (HTTP 200, ok=true, zero argv secret exposure).")
PY

# Gate 6: Production R2 read-only head-bucket via Python subprocess env (ZERO secrets in argv)
python3 - "${LIVE_ENV}" <<'PY' || rollback_to_staging "Production R2 head-bucket failed"
import os, subprocess, sys

cfg = {}
for raw in open(sys.argv[1], 'r', encoding='utf-8'):
    s = raw.strip()
    if not s or s.startswith('#') or '=' not in s: continue
    k, v = s.split('=', 1)
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
        v = v[1:-1]
    cfg[k.strip()] = v

env = os.environ.copy()
env.update({
    'AWS_ACCESS_KEY_ID': cfg['S3_ACCESS_KEY_ID'],
    'AWS_SECRET_ACCESS_KEY': cfg['S3_SECRET_ACCESS_KEY'],
    'AWS_DEFAULT_REGION': cfg.get('S3_REGION', 'auto'),
    'AWS_REQUEST_CHECKSUM_CALCULATION': 'when_required',
    'AWS_RESPONSE_CHECKSUM_VALIDATION': 'when_required',
    'AWS_EC2_METADATA_DISABLED': 'true',
})
res = subprocess.run(
    ['aws', 's3api', 'head-bucket', '--bucket', cfg['S3_BUCKET'], '--endpoint-url', cfg['S3_ENDPOINT']],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
)
if res.returncode != 0:
    raise SystemExit(f"FAIL: head-bucket failed (rc={res.returncode})")
print(f"[PASS] Gate 6: Production R2 bucket '{cfg['S3_BUCKET']}' reachable (head-bucket OK; verify Object Read & Write in Cloudflare Dashboard).")
PY

# Gate 7: DR isolation & security audit
if ! "${SECURITY_AUDIT_BIN}" >/dev/null 2>&1; then
  rollback_to_staging "DR security audit (${SECURITY_AUDIT_BIN}) failed"
fi
echo "[PASS] Gate 7: DR security audit PASS (DR untouched)."

# Mark switch completed cleanly (disarms signal rollback)
SWITCH_APPLIED=0

echo ""
echo "================================================================================"
echo "PRODUCTION SWITCH COMPLETE — ALL 7 GATES PASSED"
echo "Staging backup retained at: ${BACKUP_FILE}"
echo "Next: verify real login, orders & R2 photos on Android, Windows, iPhone from RU without VPN."
echo "================================================================================"
