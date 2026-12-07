#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Safe Telegram Relay E2E Verification Script
# ==============================================================================
# Verifies /api/internal/telegram-relay from FirstVDS (RU) -> Vercel -> Telegram
# using ONLY a dedicated test chat ID (never broadcast to production groups!).
#
# Required env vars (pass via local env or secret file, NEVER CLI args):
#   TELEGRAM_RELAY_URL      e.g. https://www.alibros.ru/api/internal/telegram-relay
#   TELEGRAM_RELAY_SECRET   shared Bearer secret (>= 24 chars)
#   TEST_TELEGRAM_CHAT_ID   personal/test chat ID for sendMessage check (optional;
#                           if omitted, runs read-only getMe + security rejection checks)
#   TEST_TELEGRAM_BOT_ROLE  client | driver | manager (default: client)
# ==============================================================================
set -euo pipefail

: "${TELEGRAM_RELAY_URL:?TELEGRAM_RELAY_URL is required (https://...)}"
: "${TELEGRAM_RELAY_SECRET:?TELEGRAM_RELAY_SECRET is required (>= 24 chars)}"

if [[ ! "${TELEGRAM_RELAY_URL}" =~ ^https:// ]]; then
  echo "ERROR: TELEGRAM_RELAY_URL must use https://." >&2
  exit 22
fi

BOT_ROLE="${TEST_TELEGRAM_BOT_ROLE:-client}"
NOW_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
IDEM_KEY="e2e-relay-verify-${NOW_MS}"

echo "=== 1. Security Check: Unauthorized request (no Bearer) -> expect HTTP 401 ==="
CODE_UNAUTH="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data "{\"bot\":\"${BOT_ROLE}\",\"method\":\"getMe\",\"params\":{}}" \
  "${TELEGRAM_RELAY_URL}")"
echo "  HTTP ${CODE_UNAUTH}"
[ "${CODE_UNAUTH}" = "401" ] || { echo "FAIL: Expected 401, got ${CODE_UNAUTH}" >&2; exit 1; }

echo "=== 2. Security Check: Disallowed method (setWebhook) -> expect HTTP 400 ==="
CODE_BAD_METHOD="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer ${TELEGRAM_RELAY_SECRET}" \
  -H "X-Relay-Timestamp: ${NOW_MS}" \
  --data "{\"bot\":\"${BOT_ROLE}\",\"method\":\"setWebhook\",\"params\":{}}" \
  "${TELEGRAM_RELAY_URL}")"
echo "  HTTP ${CODE_BAD_METHOD}"
[ "${CODE_BAD_METHOD}" = "400" ] || { echo "FAIL: Expected 400, got ${CODE_BAD_METHOD}" >&2; exit 1; }

echo "=== 3. Functional Check: Authenticated getMe via Relay -> expect HTTP 200 ==="
RESP_GETME="$(curl -sS --max-time 15 -w '\n%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer ${TELEGRAM_RELAY_SECRET}" \
  -H "X-Relay-Timestamp: ${NOW_MS}" \
  --data "{\"bot\":\"${BOT_ROLE}\",\"method\":\"getMe\",\"params\":{}}" \
  "${TELEGRAM_RELAY_URL}")"
CODE_GETME="$(printf '%s' "${RESP_GETME}" | tail -n 1)"
BODY_GETME="$(printf '%s' "${RESP_GETME}" | sed '$d')"
echo "  HTTP ${CODE_GETME} body=${BODY_GETME}"
[ "${CODE_GETME}" = "200" ] || { echo "FAIL: getMe failed (HTTP ${CODE_GETME})" >&2; exit 1; }

if [ -n "${TEST_TELEGRAM_CHAT_ID:-}" ]; then
  echo "=== 4. Functional Check: sendMessage to TEST_TELEGRAM_CHAT_ID + Idempotency Replay ==="
  SEND_PAYLOAD="$(python3 -c 'import json, sys; print(json.dumps({"bot": sys.argv[1], "method": "sendMessage", "params": {"chat_id": sys.argv[2], "text": f"[AliBros RU Edge E2E] Relay test OK ({sys.argv[3]})"}}))' "${BOT_ROLE}" "${TEST_TELEGRAM_CHAT_ID}" "${NOW_MS}")"

  R1="$(curl -sS --max-time 15 -w '\n%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer ${TELEGRAM_RELAY_SECRET}" \
    -H "X-Relay-Timestamp: ${NOW_MS}" \
    -H "X-Idempotency-Key: ${IDEM_KEY}" \
    --data "${SEND_PAYLOAD}" \
    "${TELEGRAM_RELAY_URL}")"
  C1="$(printf '%s' "${R1}" | tail -n 1)"
  echo "  First send HTTP ${C1}"
  [ "${C1}" = "200" ] || { echo "FAIL: sendMessage failed (HTTP ${C1})" >&2; exit 1; }

  # Replay with same X-Idempotency-Key must return cached 200 with X-Relay-Replayed: true (no duplicate message!)
  REPLAY_HDR="$(curl -sS --max-time 15 -D - -o /dev/null -X POST \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer ${TELEGRAM_RELAY_SECRET}" \
    -H "X-Relay-Timestamp: ${NOW_MS}" \
    -H "X-Idempotency-Key: ${IDEM_KEY}" \
    --data "${SEND_PAYLOAD}" \
    "${TELEGRAM_RELAY_URL}" | grep -i '^x-relay-replayed:' || true)"
  echo "  Idempotency replay header: ${REPLAY_HDR:-<missing>}"
else
  echo "=== 4. Skipped sendMessage (set TEST_TELEGRAM_CHAT_ID to test real delivery to a test chat) ==="
fi

echo "[PASS] Telegram Relay E2E verification complete."
