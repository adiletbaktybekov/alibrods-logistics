#!/usr/bin/env bash
# ==============================================================================
# Isolated Mock Test Suite for switch-ru-edge-to-production.sh
# Runs 100% locally in a temp directory with mock binaries & local HTTP server.
# Zero SSH, zero Production connections, zero real service restarts.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_SCRIPT="${SCRIPT_DIR}/switch-ru-edge-to-production.sh"

TMP_ROOT="$(mktemp -d)"
RELAY_PID=""
cleanup() {
  [ -n "${RELAY_PID}" ] && kill "${RELAY_PID}" 2>/dev/null || true
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

PASS=0
FAIL=0

record_pass() {
  echo "[PASS] $1"
  PASS=$((PASS + 1))
}

record_fail() {
  echo "[FAIL] $1" >&2
  FAIL=$((FAIL + 1))
}

calc_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 1. Static checks: bash -n and zero source/eval
bash -n "${TARGET_SCRIPT}" && record_pass "bash -n syntax check" || record_fail "bash -n syntax check"
if grep -En '(^|[;&[:space:]])(source|\.|eval)[[:space:]]' "${TARGET_SCRIPT}" | grep -v '^[0-9]*:#'; then
  record_fail "Static check: found source/eval in switch script"
else
  record_pass "Static check: zero source/eval in switch script"
fi

# Start local ephemeral HTTP server for Gate 5 (Telegram Relay mock)
RELAY_PORT_FILE="${TMP_ROOT}/relay.port"
RELAY_MODE_FILE="${TMP_ROOT}/relay.mode"
echo "ok" > "${RELAY_MODE_FILE}"
python3 - "${RELAY_PORT_FILE}" "${RELAY_MODE_FILE}" <<'PY' &
import http.server, json, sys
port_file, mode_file = sys.argv[1:3]

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        _ = self.rfile.read(length)
        mode = open(mode_file).read().strip()
        if mode == "ok":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"ok": True, "result": {"username": "AliBrosManagerBot"}}).encode())
        else:
            self.send_response(401)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"ok": False, "description": "Unauthorized"}).encode())
    def log_message(self, *args):
        pass

srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
RELAY_PID=$!
for _ in $(seq 1 20); do
  [ -s "${RELAY_PORT_FILE}" ] && break
  sleep 0.1
done
RELAY_PORT="$(cat "${RELAY_PORT_FILE}")"

# Prepare mock bin directory (logs every argv to check for secret leaks!)
MOCK_BIN="${TMP_ROOT}/bin"
ARGV_LOG="${TMP_ROOT}/argv.log"
STATE_DIR="${TMP_ROOT}/state"
mkdir -p "${MOCK_BIN}" "${STATE_DIR}"
: > "${ARGV_LOG}"

cat > "${MOCK_BIN}/systemctl" <<EOF
#!/usr/bin/env bash
printf 'systemctl %s\n' "\$*" >> "${ARGV_LOG}"
MODE="\$(cat "${STATE_DIR}/systemctl.mode" 2>/dev/null || echo ok)"
if [ "\$1" = "restart" ]; then
  if [ "\${MODE}" = "fail_restart_once" ]; then
    echo "ok" > "${STATE_DIR}/systemctl.mode"
    exit 1
  elif [ "\${MODE}" = "fail_restart_always" ]; then
    exit 1
  elif [ "\${MODE}" = "slow_for_signal" ]; then
    sleep 5
    exit 0
  fi
  exit 0
fi
if [ "\$1" = "is-active" ]; then
  if [ "\${MODE}" = "not_active" ]; then
    exit 3
  fi
  echo "active"
  exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/curl" <<EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "${ARGV_LOG}"
URL="\${@: -1}"
if [[ "\${URL}" == *"/api/health"* ]]; then
  if [[ "\$*" == *"127.0.0.1:3000"* ]]; then
    [ "\$(cat "${STATE_DIR}/gate1.mode" 2>/dev/null || echo ok)" = "ok" ] || exit 7
    echo '{"status":"healthy"}'
    exit 0
  fi
  G2="\$(cat "${STATE_DIR}/gate2.mode" 2>/dev/null || echo ok)"
  if [ "\${G2}" = "fenced" ]; then
    echo '{"status":"healthy","uptimeSeconds":5,"region":"ru-mirror","fencing":{"isFenced":true,"writeAllowed":false,"state":"STANDBY_READ_ONLY"},"services":{"database":"connected"}}'
    # Reset so rollback health check succeeds
    echo "ok" > "${STATE_DIR}/gate2.mode"
  elif [ "\${G2}" = "stale_uptime" ]; then
    echo '{"status":"healthy","uptimeSeconds":999,"region":"ru-mirror","fencing":{"isFenced":false,"writeAllowed":true,"state":"PRIMARY_ACTIVE"},"services":{"database":"connected"}}'
    echo "ok" > "${STATE_DIR}/gate2.mode"
  else
    echo '{"status":"healthy","uptimeSeconds":4,"region":"ru-mirror","fencing":{"isFenced":false,"writeAllowed":true,"state":"PRIMARY_ACTIVE"},"services":{"database":"connected"},"performance":{"memoryUsageMb":48}}'
  fi
  exit 0
fi
if [[ "\${URL}" == *"/api/auth/login"* ]]; then
  G4="\$(cat "${STATE_DIR}/gate4.mode" 2>/dev/null || echo ok)"
  [ "\${G4}" = "ok" ] && printf '401' || printf '500'
  exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/psql" <<EOF
#!/usr/bin/env bash
printf 'psql %s\n' "\$*" >> "${ARGV_LOG}"
G3="\$(cat "${STATE_DIR}/gate3.mode" 2>/dev/null || echo ok)"
if [ "\${G3}" = "ok" ]; then
  echo "neondb|wild-sea-86447159|br-snowy-violet-b93o61cs|23|true|_prisma_migrations,audit_logs,client_profiles,driver_photo_sessions,driver_profiles,idempotency_keys,integration_settings,manager_profiles,news_articles,news_deliveries,notifications,order_assignments,order_destinations,order_items,order_photos,order_status_history,orders,rate_limit_entries,telegram_accounts,telegram_pairing_codes,telegram_processed_updates,users,warehouses"
  exit 0
elif [ "\${G3}" = "wrong_branch" ]; then
  echo "neondb|wild-sea-86447159|br-wrong-branch-000|23|t|users,orders"
  exit 0
else
  echo "neondb|wild-sea-86447159|br-snowy-violet-b93o61cs|23|t|users"
  exit 0
fi
EOF

cat > "${MOCK_BIN}/aws" <<EOF
#!/usr/bin/env bash
printf 'aws %s\n' "\$*" >> "${ARGV_LOG}"
G6="\$(cat "${STATE_DIR}/gate6.mode" 2>/dev/null || echo ok)"
[ "\${G6}" = "ok" ] && exit 0 || exit 1
EOF

cat > "${MOCK_BIN}/mock-dr-audit.sh" <<EOF
#!/usr/bin/env bash
G7="\$(cat "${STATE_DIR}/gate7.mode" 2>/dev/null || echo ok)"
[ "\${G7}" = "ok" ] && exit 0 || exit 1
EOF

chmod +x "${MOCK_BIN}/"*

# Synthetic Staging app.env & DR backup.env
LIVE_ENV="${TMP_ROOT}/app.env"
DR_ENV="${TMP_ROOT}/backup.env"
PWN_MARKER="${TMP_ROOT}/pwned_injection_marker"

cat > "${DR_ENV}" <<'EOF'
STANDBY_WRITE_ENABLED=false
ALLOW_PRODUCTION_BACKUP=false
BACKUP_ENV_LABEL=staging
EOF
chmod 0600 "${DR_ENV}"
DR_ORIG_SHA="$(calc_sha "${DR_ENV}")"

write_staging_live() {
  cat > "${LIVE_ENV}" <<'EOF'
NODE_ENV=production
APP_REGION=ru-mirror
DATABASE_URL="postgresql://staging:staging@ep-soft-silence-bgbl1fpn-pooler.c-9.eu-central-1.aws.neon.tech/neondb?sslmode=require"
EOF
  chmod 0640 "${LIVE_ENV}"
}

SECRET_JWT="SUPER_SECRET_JWT_DO_NOT_LEAK_\$(touch ${PWN_MARKER})_0123456789"
SECRET_RELAY="SUPER_SECRET_RELAY_DO_NOT_LEAK_\`touch ${PWN_MARKER}\`_0123456789"
SECRET_R2="SUPER_SECRET_R2_KEY_DO_NOT_LEAK_0123456789"

CAND_OK="${TMP_ROOT}/prod-candidate.env"
cat > "${CAND_OK}" <<EOF
NODE_ENV=production
APP_REGION=ru-mirror
HOSTNAME=127.0.0.1
PORT=3000
NEXT_PUBLIC_APP_URL=https://ru.alibros.ru
JWT_EXPIRES_IN=7d
DATABASE_URL="postgresql://produser:prodpass@ep-restless-wave-b9k0ye9q-pooler.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require"
DIRECT_URL="postgresql://produser:prodpass@ep-restless-wave-b9k0ye9q.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require"
JWT_SECRET="${SECRET_JWT}"
CRON_SECRET="cron-secret-value-min-16-chars"
S3_ENDPOINT="https://00000000000000000000000000000000.r2.cloudflarestorage.com"
S3_BUCKET="alibros-logistics-files"
S3_REGION=auto
S3_ACCESS_KEY_ID="r2-access-key-id-test"
S3_SECRET_ACCESS_KEY="${SECRET_R2}"
TELEGRAM_RELAY_URL="https://www.alibros.ru/api/internal/telegram-relay"
TELEGRAM_RELAY_SECRET="${SECRET_RELAY}"
TELEGRAM_ENABLE_GROUP_NOTIFICATIONS=true
TELEGRAM_MANAGER_GROUP_CHAT_ID="-1003893397086"
TELEGRAM_MANAGER_GROUP_TOPIC_ID="8"
EOF
chmod 0600 "${CAND_OK}"

reset_mocks() {
  echo "ok" > "${STATE_DIR}/systemctl.mode"
  echo "ok" > "${STATE_DIR}/gate1.mode"
  echo "ok" > "${STATE_DIR}/gate2.mode"
  echo "ok" > "${STATE_DIR}/gate3.mode"
  echo "ok" > "${STATE_DIR}/gate4.mode"
  echo "ok" > "${RELAY_MODE_FILE}"
  echo "ok" > "${STATE_DIR}/gate6.mode"
  echo "ok" > "${STATE_DIR}/gate7.mode"
  write_staging_live
  STAGING_SHA="$(calc_sha "${LIVE_ENV}")"
}

run_switch() {
  PATH="${MOCK_BIN}:${PATH}" \
  ALLOW_NON_ROOT_FOR_TESTS=1 \
  LIVE_APP_ENV="${LIVE_ENV}" \
  DR_BACKUP_ENV="${DR_ENV}" \
  SWITCH_SECURITY_AUDIT_BIN="${MOCK_BIN}/mock-dr-audit.sh" \
  SWITCH_TELEGRAM_RELAY_URL_OVERRIDE="http://127.0.0.1:${RELAY_PORT}/relay" \
  SWITCH_READY_POLL_INTERVAL=0.1 \
  SWITCH_READY_POLL_ATTEMPTS=3 \
  "${TARGET_SCRIPT}" "$@"
}

# 2. Dry-run positive & negative tests
run_switch --dry-run "${CAND_OK}" >/dev/null && record_pass "Positive --dry-run (with quoted shell metacharacters in secrets)" || record_fail "Positive --dry-run"
[ ! -e "${PWN_MARKER}" ] && record_pass "Zero shell execution of \$() and backticks during --dry-run" || record_fail "Shell injection executed!"

# Bad perms (0644)
CAND_BAD="${TMP_ROOT}/cand_bad.env"
cp "${CAND_OK}" "${CAND_BAD}"; chmod 0644 "${CAND_BAD}"
(! run_switch --dry-run "${CAND_BAD}" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects mode 0644" || record_fail "Failed to reject 0644"

# Symlink
ln -sf "${CAND_OK}" "${TMP_ROOT}/cand_link.env"
(! run_switch --dry-run "${TMP_ROOT}/cand_link.env" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects symlink" || record_fail "Failed to reject symlink"

# Duplicate key
cp "${CAND_OK}" "${CAND_BAD}"; chmod 0600 "${CAND_BAD}"; echo "PORT=3000" >> "${CAND_BAD}"
(! run_switch --dry-run "${CAND_BAD}" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects duplicate key" || record_fail "Failed to reject duplicate key"

# Unknown / forbidden key
cp "${CAND_OK}" "${CAND_BAD}"; chmod 0600 "${CAND_BAD}"; echo "PRIMARY_FENCED=true" >> "${CAND_BAD}"
(! run_switch --dry-run "${CAND_BAD}" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects unknown key PRIMARY_FENCED" || record_fail "Failed to reject unknown key"

# Unquoted shell injection
sed 's/^PORT=3000$/PORT=3000;touch \/tmp\/x/' "${CAND_OK}" > "${CAND_BAD}"; chmod 0600 "${CAND_BAD}"
(! run_switch --dry-run "${CAND_BAD}" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects unquoted semicolon injection" || record_fail "Failed to reject unquoted injection"

# Markdown-wrapped TELEGRAM_RELAY_URL
sed 's|^TELEGRAM_RELAY_URL=.*|TELEGRAM_RELAY_URL="[https://www.alibros.ru/api/internal/telegram-relay](https://www.alibros.ru/api/internal/telegram-relay)"|' "${CAND_OK}" > "${CAND_BAD}"; chmod 0600 "${CAND_BAD}"
(! run_switch --dry-run "${CAND_BAD}" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects Markdown-wrapped TELEGRAM_RELAY_URL" || record_fail "Failed to reject Markdown URL"

# Optional CRON_SECRET omitted (Google Sheets deferred)
grep -v '^CRON_SECRET=' "${CAND_OK}" > "${CAND_BAD}"; chmod 0600 "${CAND_BAD}"
run_switch --dry-run "${CAND_BAD}" >/dev/null && record_pass "Positive --dry-run: accepts candidate without optional CRON_SECRET" || record_fail "Failed to accept omitted optional CRON_SECRET"

# Short CRON_SECRET when provided
sed 's/^CRON_SECRET=.*/CRON_SECRET="too-short"/' "${CAND_OK}" > "${CAND_BAD}"; chmod 0600 "${CAND_BAD}"
(! run_switch --dry-run "${CAND_BAD}" >/dev/null 2>&1) && record_pass "Negative --dry-run: rejects short CRON_SECRET (<16) when provided" || record_fail "Failed to reject short CRON_SECRET"

# Missing approval flag
(! run_switch --apply "${CAND_OK}" >/dev/null 2>&1) && record_pass "Negative --apply: rejects missing --i-have-owner-approval" || record_fail "Failed to reject missing approval"

# 3. Full --apply happy path + secret leak audit
reset_mocks
OUT_ALL="${TMP_ROOT}/happy.out"
: > "${ARGV_LOG}"
if run_switch --apply "${CAND_OK}" --i-have-owner-approval >"${OUT_ALL}" 2>&1; then
  record_pass "Full --apply happy path (all 7 gates PASS)"
else
  record_fail "Full --apply happy path failed: $(cat "${OUT_ALL}")"
fi
[ ! -e "${PWN_MARKER}" ] && record_pass "Zero shell execution of \$() and backticks during --apply" || record_fail "Shell injection executed during --apply!"

if grep -qE "SUPER_SECRET_JWT|SUPER_SECRET_RELAY|SUPER_SECRET_R2|prodpass" "${OUT_ALL}" "${ARGV_LOG}"; then
  record_fail "SECRET LEAK DETECTED in stdout/stderr/argv!"
else
  record_pass "Zero secrets leaked in stdout, stderr, or process argv"
fi

# 4. Simulate failure of systemctl restart & EVERY gate (1-7) and verify auto-rollback + Staging SHA-256
test_gate_rollback() {
  local label="$1"
  local setup_cmd="$2"
  reset_mocks
  eval "${setup_cmd}"
  set +e
  run_switch --apply "${CAND_OK}" --i-have-owner-approval >/dev/null 2>&1
  local rc=$?
  set -e
  local after_sha
  after_sha="$(calc_sha "${LIVE_ENV}")"
  if [ "${rc}" -eq 20 ] && [ "${after_sha}" = "${STAGING_SHA}" ]; then
    record_pass "Rollback on ${label} (exit=20, Staging SHA-256 verified)"
  else
    record_fail "Rollback on ${label} FAILED (rc=${rc}, sha_match=$([ "${after_sha}" = "${STAGING_SHA}" ] && echo yes || echo no))"
  fi
}

test_gate_rollback "systemctl restart failure" 'echo "fail_restart_once" > "${STATE_DIR}/systemctl.mode"'
test_gate_rollback "Gate 1 (service readiness)" 'echo "fail" > "${STATE_DIR}/gate1.mode"'
test_gate_rollback "Gate 2 (isFenced=true)" 'echo "fenced" > "${STATE_DIR}/gate2.mode"'
test_gate_rollback "Gate 2 (stale uptimeSeconds)" 'echo "stale_uptime" > "${STATE_DIR}/gate2.mode"'
test_gate_rollback "Gate 3 (wrong Production branch)" 'echo "wrong_branch" > "${STATE_DIR}/gate3.mode"'
test_gate_rollback "Gate 3 (missing core tables)" 'echo "missing_tables" > "${STATE_DIR}/gate3.mode"'
test_gate_rollback "Gate 4 (Auth HTTP 500)" 'echo "fail" > "${STATE_DIR}/gate4.mode"'
test_gate_rollback "Gate 5 (Telegram Relay 401)" 'echo "fail" > "${RELAY_MODE_FILE}"'
test_gate_rollback "Gate 6 (R2 head-bucket failure)" 'echo "fail" > "${STATE_DIR}/gate6.mode"'
test_gate_rollback "Gate 7 (DR security audit failure)" 'echo "fail" > "${STATE_DIR}/gate7.mode"'

# 5. Simulate SIGTERM and SIGHUP after atomic swap (reset SIG_DFL like real SSH session)
for sig in TERM HUP; do
  reset_mocks
  echo "slow_for_signal" > "${STATE_DIR}/systemctl.mode"
  env \
    PATH="${MOCK_BIN}:${PATH}" \
    ALLOW_NON_ROOT_FOR_TESTS=1 \
    LIVE_APP_ENV="${LIVE_ENV}" \
    DR_BACKUP_ENV="${DR_ENV}" \
    SWITCH_SECURITY_AUDIT_BIN="${MOCK_BIN}/mock-dr-audit.sh" \
    SWITCH_TELEGRAM_RELAY_URL_OVERRIDE="http://127.0.0.1:${RELAY_PORT}/relay" \
    SWITCH_READY_POLL_INTERVAL=0.1 \
    SWITCH_READY_POLL_ATTEMPTS=3 \
    python3 -c '
import os, signal, sys
signal.signal(signal.SIGHUP, signal.SIG_DFL)
signal.signal(signal.SIGTERM, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])
' "${TARGET_SCRIPT}" --apply "${CAND_OK}" --i-have-owner-approval \
    >/dev/null 2>&1 &
  SPID=$!
  sleep 0.5
  # Switch mock back to ok so rollback restart succeeds
  echo "ok" > "${STATE_DIR}/systemctl.mode"
  kill "-${sig}" "${SPID}" 2>/dev/null || true
  set +e
  wait "${SPID}"
  SRC=$?
  set -e
  AFTER_SHA="$(calc_sha "${LIVE_ENV}")"
  if [ "${SRC}" -eq 20 ] && [ "${AFTER_SHA}" = "${STAGING_SHA}" ]; then
    record_pass "Signal SIG${sig} after atomic swap triggered rollback (exit=20, Staging SHA-256 verified)"
  else
    record_fail "Signal SIG${sig} rollback FAILED (rc=${SRC}, sha_match=$([ "${AFTER_SHA}" = "${STAGING_SHA}" ] && echo yes || echo no))"
  fi
done

# 6. Simulate rollback failure -> distinct exit code 99
reset_mocks
echo "fail_restart_always" > "${STATE_DIR}/systemctl.mode"
set +e
run_switch --apply "${CAND_OK}" --i-have-owner-approval >/dev/null 2>&1
RB_FAIL_RC=$?
set -e
if [ "${RB_FAIL_RC}" -eq 99 ]; then
  record_pass "Rollback failure returns distinct critical exit code 99"
else
  record_fail "Rollback failure returned rc=${RB_FAIL_RC} (expected 99)"
fi

# 7. Verify DR backup.env was NEVER modified
DR_AFTER_SHA="$(calc_sha "${DR_ENV}")"
if [ "${DR_ORIG_SHA}" = "${DR_AFTER_SHA}" ]; then
  record_pass "DR backup.env completely untouched (SHA-256 unchanged)"
else
  record_fail "DR backup.env was modified!"
fi

echo ""
echo "=== TEST SUMMARY: PASS=${PASS}, FAIL=${FAIL} ==="
[ "${FAIL}" -eq 0 ]
