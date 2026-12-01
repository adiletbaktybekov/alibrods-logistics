#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Controlled Telegram Webhook Switcher (Failover / Failback)
# ==============================================================================
# Usage (operator executes ONLY after fencing old Primary and promoting target):
#   ./infra/yandex-cloud/switch-telegram-webhooks.sh status
#   ./infra/yandex-cloud/switch-telegram-webhooks.sh switch https://ru.alibros.ru
#   ./infra/yandex-cloud/switch-telegram-webhooks.sh switch https://www.alibros.ru
#
# Required env vars (never hardcoded or logged):
#   TELEGRAM_CLIENT_BOT_TOKEN, TELEGRAM_DRIVER_BOT_TOKEN, TELEGRAM_MANAGER_BOT_TOKEN,
#   TELEGRAM_BOT_WEBHOOK_SECRET
# ==============================================================================
set -euo pipefail

CMD="${1:-status}"
TARGET_BASE="${2:-}"

check_bot() {
  local role="$1"
  local token="$2"
  if [ -z "${token}" ]; then
    echo "  [${role}] token not set — skipped"
    return 0
  fi
  local info
  info="$(curl -sS -m 10 "https://api.telegram.org/bot${token}/getWebhookInfo")"
  echo "${info}" | node -e "
    const d = JSON.parse(require('fs').readFileSync(0,'utf8'));
    console.log('  [${role}] ok=' + d.ok + ' url=' + (d.result?.url || 'NONE') + ' pending=' + (d.result?.pending_update_count ?? '?') + ' last_error=' + (d.result?.last_error_message || 'none'));
  "
}

switch_bot() {
  local role="$1"
  local token="$2"
  local base="$3"
  local secret="$4"
  if [ -z "${token}" ]; then
    echo "  [${role}] token not set — skipped"
    return 0
  fi
  local webhook_url="${base%/}/api/telegram/webhook?bot=${role}"
  local res
  res="$(curl -sS -m 10 -X POST "https://api.telegram.org/bot${token}/setWebhook" \
    -H "Content-Type: application/json" \
    -d "{\"url\":\"${webhook_url}\",\"secret_token\":\"${secret}\",\"drop_pending_updates\":false}")"
  echo "${res}" | node -e "
    const d = JSON.parse(require('fs').readFileSync(0,'utf8'));
    if (!d.ok) { console.error('  [${role}] FAILED:', d.description); process.exit(1); }
    console.log('  [${role}] setWebhook OK -> ${webhook_url}');
  "
  check_bot "${role}" "${token}"
}

case "${CMD}" in
  status)
    echo "=== Current Telegram Webhook Status ==="
    check_bot "client" "${TELEGRAM_CLIENT_BOT_TOKEN:-}"
    check_bot "driver" "${TELEGRAM_DRIVER_BOT_TOKEN:-}"
    check_bot "manager" "${TELEGRAM_MANAGER_BOT_TOKEN:-}"
    ;;
  switch)
    if [ -z "${TARGET_BASE}" ]; then
      echo "ERROR: Target base URL required (e.g. https://ru.alibros.ru or https://www.alibros.ru)"
      exit 1
    fi
    : "${TELEGRAM_BOT_WEBHOOK_SECRET:?TELEGRAM_BOT_WEBHOOK_SECRET is required}"
    echo "=== Switching Telegram Webhooks to ${TARGET_BASE} ==="
    switch_bot "client" "${TELEGRAM_CLIENT_BOT_TOKEN:-}" "${TARGET_BASE}" "${TELEGRAM_BOT_WEBHOOK_SECRET}"
    switch_bot "driver" "${TELEGRAM_DRIVER_BOT_TOKEN:-}" "${TARGET_BASE}" "${TELEGRAM_BOT_WEBHOOK_SECRET}"
    switch_bot "manager" "${TELEGRAM_MANAGER_BOT_TOKEN:-}" "${TARGET_BASE}" "${TELEGRAM_BOT_WEBHOOK_SECRET}"
    ;;
  *)
    echo "Usage: $0 {status|switch <TARGET_BASE_URL>}"
    exit 1
    ;;
esac
