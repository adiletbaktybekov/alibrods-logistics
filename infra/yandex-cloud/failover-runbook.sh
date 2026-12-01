#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Multi-Tier Failover & Failback Operator Runbook
# ==============================================================================
# Usage:
#   ./infra/yandex-cloud/failover-runbook.sh status
#   ./infra/yandex-cloud/failover-runbook.sh verify-fenced [BASE_URL]
#   ./infra/yandex-cloud/failover-runbook.sh promote-check
#
# Actual state transitions (fence-primary, promote-ru, failback) require explicit
# operator execution to prevent accidental Production mutation or split-brain.
# ==============================================================================
set -euo pipefail

CMD="${1:-help}"
RU_BASE_URL="${RU_BASE_URL:-https://bbau3hrfpjkbl4hngp6d.containers.yandexcloud.net}"
PRIMARY_BASE_URL="${PRIMARY_BASE_URL:-https://www.alibros.ru}"

verify_node_fenced() {
  local target_base="${1}"
  local probe_url="${target_base%/}/login"
  echo "Probing mutating request (Next-Action POST) against ${probe_url}..."

  local tmp_headers tmp_body http_code
  tmp_headers="$(mktemp /tmp/fence-headers.XXXXXX)"
  tmp_body="$(mktemp /tmp/fence-body.XXXXXX)"
  trap 'rm -f "${tmp_headers}" "${tmp_body}"' RETURN

  # Safe read-only-equivalent probe: POST with Next-Action header intercepted by
  # middleware.ts BEFORE any DB write when PRIMARY_FENCED=true or MAINTENANCE_MODE=true.
  http_code="$(curl -sS -m 10 -o "${tmp_body}" -D "${tmp_headers}" -w "%{http_code}" \
    -X POST \
    -H "Content-Type: text/plain;charset=UTF-8" \
    -H "Next-Action: fencing-probe-noop" \
    --data "[]" \
    "${probe_url}" || echo "000")"

  if [ "${http_code}" = "503" ] && grep -qi "PRIMARY_FENCED" "${tmp_body}" && grep -qi "X-Cluster-Fenced: true" "${tmp_headers}"; then
    echo "PASS: ${target_base} is FENCED (HTTP 503, PRIMARY_FENCED, X-Cluster-Fenced: true)."
    return 0
  fi

  echo "FAIL: ${target_base} is NOT fenced! Received HTTP ${http_code}."
  echo "PROMOTION DENIED: Do NOT promote Standby until Primary rejects all write requests with HTTP 503 PRIMARY_FENCED."
  return 1
}

case "${CMD}" in
  status|precheck)
    echo "=== Checking Standby (Yandex Cloud) Health ==="
    curl -sS -m 10 "${RU_BASE_URL%/}/api/health" | node -e "console.log(JSON.stringify(JSON.parse(require('fs').readFileSync(0,'utf8')), null, 2))" || echo "Standby unreachable"
    echo ""
    echo "=== Checking Primary (${PRIMARY_BASE_URL}) Health (Read-Only GET) ==="
    curl -sS -m 10 "${PRIMARY_BASE_URL%/}/api/health" | node -e "console.log(JSON.stringify(JSON.parse(require('fs').readFileSync(0,'utf8')), null, 2))" || echo "Primary unreachable"
    ;;
  verify-fenced)
    TARGET="${2:-${PRIMARY_BASE_URL}}"
    verify_node_fenced "${TARGET}"
    ;;
  promote-check)
    echo "=== Mandatory Split-Brain Gate before Standby Promotion ==="
    if ! verify_node_fenced "${PRIMARY_BASE_URL}"; then
      echo "ABORTED: Primary fencing verification failed. Standby promotion is BLOCKED."
      exit 2
    fi
    echo "=== Verifying Standby Health ==="
    STANDBY_STATUS="$(curl -sS -m 10 "${RU_BASE_URL%/}/api/health" | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).status || 'unknown')")"
    if [ "${STANDBY_STATUS}" != "healthy" ]; then
      echo "ABORTED: Standby health status is '${STANDBY_STATUS}' (expected 'healthy')."
      exit 3
    fi
    echo "GATE PASSED: Primary is verified FENCED and Standby is healthy. Operator may proceed with promotion."
    ;;
  help|*)
    cat <<'EOF'
AliBros DR Failover & Failback Runbook (Zero Split-Brain Protocol)

Actual application fencing env vars (middleware.ts & FencingService):
  - Fence ON:  PRIMARY_FENCED=true  (or MAINTENANCE_MODE=true)
  - Fence OFF: PRIMARY_FENCED=false and MAINTENANCE_MODE=false

Phase A — Failover (EU Primary -> RU Standby):
  1. FENCE PRIMARY (Tier 1 App + Tier 2 DB):
     - Vercel env: set PRIMARY_FENCED=true (and/or MAINTENANCE_MODE=true) and redeploy.
       (Middleware blocks POST/PUT/PATCH/DELETE/Next-Action with HTTP 503 PRIMARY_FENCED;
        Telegram webhook and Google Sheets cron also return HTTP 503.)
     - Neon DB: ALTER ROLE <app_role> SET default_transaction_read_only = on;
       + SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '<app_role>' AND pid <> pg_backend_pid();
  2. MANDATORY FENCING VERIFICATION GATE (BLOCKS PROMOTION ON FAILURE):
     - Run: ./infra/yandex-cloud/failover-runbook.sh promote-check
     - If exit code != 0, STOP IMMEDIATELY. Do NOT promote Standby.
  3. VERIFY DATA SYNC & SEQUENCE ON RU STANDBY:
     - Confirm latest snapshot/replication drain completed (lag = 0) and drop subscription if using logical replication.
     - Sync sequence: SELECT setval('order_number_seq', GREATEST(nextval('order_number_seq'), <max_order_num> + 100));
  4. PROMOTE RU STANDBY (ONLY AFTER STEP 2 PASSES):
     - Deploy Yandex Serverless Container revision with:
       PRIMARY_FENCED=false, MAINTENANCE_MODE=false, APP_REGION=RU, ORDER_NUMBER_PREFIX=RU-
     - Verify https://ru.alibros.ru/api/health returns status=healthy.
  5. SWITCH EXTERNAL INTEGRATIONS (ONLY AFTER STEP 4):
     - Switch Telegram Bot webhooks to https://ru.alibros.ru/api/telegram/webhook
     - Point Google Sheets cron scheduler to https://ru.alibros.ru/api/cron/google-sheets-sync

Phase B — Failback (RU Standby -> EU Primary):
  1. FENCE RU STANDBY:
     - Deploy Yandex Container with PRIMARY_FENCED=true, MAINTENANCE_MODE=true.
     - Verify with: ./infra/yandex-cloud/failover-runbook.sh verify-fenced https://ru.alibros.ru
     - Set RU DB app role read-only and terminate active write sessions.
  2. REVERSE SYNC RU -> EU:
     - Sync delta rows (users, client_profiles, orders with RU- prefix, order_destinations,
       order_items, order_status_history, order_photos, audit_logs) back to EU Primary.
  3. UN-FENCE EU PRIMARY:
     - Restore Neon app role read-write, set Vercel PRIMARY_FENCED=false and MAINTENANCE_MODE=false.
     - Restore Telegram webhooks and Google Sheets cron to www.alibros.ru.
  4. RE-ESTABLISH STANDBY SYNC EU -> RU.
EOF
    ;;
esac
