#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Multi-Tier Failover & Failback Operator Runbook
# ==============================================================================
# Usage:
#   ./infra/yandex-cloud/failover-runbook.sh precheck
#   ./infra/yandex-cloud/failover-runbook.sh status
#
# Actual state transitions (fence-primary, promote-ru, failback) are documented
# as explicit manual commands requiring operator confirmation to prevent
# accidental Production mutation or split-brain.
# ==============================================================================
set -euo pipefail

CMD="${1:-help}"
RU_URL="${RU_HEALTH_URL:-https://bbau3hrfpjkbl4hngp6d.containers.yandexcloud.net/api/health}"
PRIMARY_URL="${PRIMARY_HEALTH_URL:-https://www.alibros.ru/api/health}"

case "${CMD}" in
  status|precheck)
    echo "=== Checking Standby (Yandex Cloud) Health ==="
    curl -sS -m 10 "${RU_URL}" | node -e "console.log(JSON.stringify(JSON.parse(require('fs').readFileSync(0,'utf8')), null, 2))" || echo "Standby unreachable"
    echo ""
    echo "=== Checking Primary (www.alibros.ru) Health (Read-Only GET) ==="
    curl -sS -m 10 "${PRIMARY_URL}" | node -e "console.log(JSON.stringify(JSON.parse(require('fs').readFileSync(0,'utf8')), null, 2))" || echo "Primary unreachable"
    ;;
  help|*)
    cat <<'EOF'
AliBros DR Failover & Failback Runbook (Zero Split-Brain Protocol)

Phase A — Failover (EU Primary -> RU Standby):
  1. FENCE PRIMARY (Tier 1 App + Tier 2 DB):
     - Vercel env: set DR_FENCING_MODE=FENCED and redeploy (blocks all writes, cron, Telegram webhook -> 503).
     - Neon DB: ALTER ROLE <app_role> SET default_transaction_read_only = on;
       + SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '<app_role>' AND pid <> pg_backend_pid();
  2. VERIFY REPLICATION DRAIN ON RU STANDBY:
     - Check pg_stat_subscription lag = 0, then DROP SUBSCRIPTION alibros_eu_to_ru_sub;
     - Sync sequence: SELECT setval('order_number_seq', GREATEST(nextval('order_number_seq'), <max_order_num> + 100));
  3. PROMOTE RU STANDBY:
     - Deploy Yandex Serverless Container revision with:
       DR_FENCING_MODE=ACTIVE, APP_REGION=RU, ORDER_NUMBER_PREFIX=RU-
     - Verify https://ru.alibros.ru/api/health returns status=healthy.
  4. SWITCH EXTERNAL INTEGRATIONS (ONLY AFTER STEP 1-3):
     - Switch Telegram Bot webhooks to https://ru.alibros.ru/api/telegram/webhook
     - Point Google Sheets cron scheduler to https://ru.alibros.ru/api/cron/google-sheets-sync

Phase B — Failback (RU Standby -> EU Primary):
  1. FENCE RU STANDBY:
     - Deploy Yandex Container with DR_FENCING_MODE=FENCED.
     - Set RU DB app role read-only and terminate active write sessions.
  2. REVERSE SYNC RU -> EU:
     - Sync delta rows (users, client_profiles, orders with RU- prefix, order_destinations,
       order_items, order_status_history, order_photos, audit_logs) via pg16 reverse replication
       or transactional delta script with origin tracking.
  3. UN-FENCE EU PRIMARY:
     - Restore Neon app role read-write, set Vercel DR_FENCING_MODE=ACTIVE.
     - Restore Telegram webhooks and Google Sheets cron to www.alibros.ru.
  4. RE-ESTABLISH STANDBY REPLICATION EU -> RU.
EOF
    ;;
esac
