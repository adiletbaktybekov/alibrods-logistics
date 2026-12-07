#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — DR Backup Failure Notification Handler
# ==============================================================================
# Invoked automatically by systemd via:
#   OnFailure=alibros-dr-notify-failure@%n.service
#
# Capabilities:
#   - Always writes a sanitized incident entry to /var/log/alibros-dr/alerts.log
#     and syslog (journald), even if outbound network is unavailable.
#   - Anti-spam cooldown per failed unit (DR_ALERT_COOLDOWN_SEC, default 900s),
#     overridable with --force for testing.
#   - Optional external delivery (configured in /etc/alibros-dr/backup.env):
#       1) Generic JSON webhook: DR_ALERT_WEBHOOK_URL (+ optional DR_ALERT_WEBHOOK_HEADER)
#       2) Telegram Bot API / Relay: DR_ALERT_TELEGRAM_BOT_TOKEN + DR_ALERT_TELEGRAM_CHAT_ID
#          (+ optional DR_ALERT_TELEGRAM_API_BASE, e.g. relay URL if api.telegram.org is blocked)
#   - Never prints tokens, secrets, passwords, or database URIs.
# ==============================================================================
set -euo pipefail

FAILED_UNIT="${1:-unknown.service}"
FORCE_SEND="${2:-}"
ENV_LABEL="${BACKUP_ENV_LABEL:-staging}"
HOST_NAME="$(hostname -f 2>/dev/null || hostname)"
STAMP_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date -u +%s)"

ALERT_LOG_DIR="${DR_ALERT_LOG_DIR:-/var/log/alibros-dr}"
ALERT_LOG_FILE="${ALERT_LOG_DIR}/alerts.log"
STATE_DIR="${DR_ALERT_STATE_DIR:-/run/alibros-dr}"
COOLDOWN_SEC="${DR_ALERT_COOLDOWN_SEC:-900}"

mkdir -p "${ALERT_LOG_DIR}" "${STATE_DIR}" 2>/dev/null || true

# Collect & sanitize recent journal lines for the failed unit (never leak URIs/tokens)
UNIT_LOGS=""
if command -v journalctl >/dev/null 2>&1; then
  UNIT_LOGS="$(journalctl -u "${FAILED_UNIT}" -n 12 --no-pager -o short-iso 2>/dev/null || true)"
fi
SANITIZED_LOGS="$(printf '%s' "${UNIT_LOGS}" | sed -E \
  -e 's#(postgres(ql)?://)[^[:space:]]+#\1<REDACTED>#g' \
  -e 's#(AWS_SECRET_ACCESS_KEY|AWS_ACCESS_KEY_ID|PGPASSWORD|TOKEN|SECRET)=[^[:space:]]+#\1=<REDACTED>#gi')"

SUMMARY_LINE="[${STAMP_UTC}] [DR-ALERT] env=${ENV_LABEL} host=${HOST_NAME} unit=${FAILED_UNIT} FAILED"

# Always record locally first
{
  echo "================================================================================"
  echo "${SUMMARY_LINE}"
  if [ -n "${SANITIZED_LOGS}" ]; then
    echo "${SANITIZED_LOGS}"
  else
    echo "(no recent journalctl lines available for ${FAILED_UNIT})"
  fi
} >> "${ALERT_LOG_FILE}" 2>/dev/null || true

if command -v logger >/dev/null 2>&1; then
  logger -t alibros-dr-alert -p user.err "${SUMMARY_LINE}" || true
fi
echo "${SUMMARY_LINE}"

# Anti-spam cooldown check for external notifications
SAFE_UNIT_KEY="$(printf '%s' "${FAILED_UNIT}" | tr -c 'A-Za-z0-9_.-' '_')"
COOLDOWN_FILE="${STATE_DIR}/alert-last-${SAFE_UNIT_KEY}.ts"
if [ "${FORCE_SEND}" != "--force" ] && [ -f "${COOLDOWN_FILE}" ]; then
  LAST_SENT="$(cat "${COOLDOWN_FILE}" 2>/dev/null || echo 0)"
  if [[ "${LAST_SENT}" =~ ^[0-9]+$ ]]; then
    ELAPSED=$((NOW_EPOCH - LAST_SENT))
    if [ "${ELAPSED}" -lt "${COOLDOWN_SEC}" ]; then
      echo "[${STAMP_UTC}] Cooldown active for ${FAILED_UNIT} (${ELAPSED}s < ${COOLDOWN_SEC}s); external alert suppressed (logged locally)."
      exit 0
    fi
  fi
fi

SENT_EXTERNAL=0
EXT_ERRORS=0

# Build JSON payload safely via python3
PAYLOAD_JSON="$(printf '%s' "${SANITIZED_LOGS}" | python3 -c '
import json, sys
stamp, env_label, host, unit = sys.argv[1:5]
logs = sys.stdin.read().strip()
text = f"[AliBros DR ALERT] env={env_label} host={host}\nUnit FAILED: {unit}\nTime (UTC): {stamp}\n\nRecent logs:\n{logs[-1500:]}"
print(json.dumps({
    "service": "alibros-dr",
    "severity": "critical",
    "env": env_label,
    "host": host,
    "unit": unit,
    "timestamp_utc": stamp,
    "text": text,
    "message": text,
}))
' "${STAMP_UTC}" "${ENV_LABEL}" "${HOST_NAME}" "${FAILED_UNIT}")"

# Transport 1: Generic JSON Webhook (Slack / Discord / n8n / Custom Relay)
if [ -n "${DR_ALERT_WEBHOOK_URL:-}" ]; then
  if [[ ! "${DR_ALERT_WEBHOOK_URL}" =~ ^https?:// ]]; then
    echo "[${STAMP_UTC}] ERROR: Invalid DR_ALERT_WEBHOOK_URL scheme." >&2
    EXT_ERRORS=$((EXT_ERRORS + 1))
  else
    CURL_ARGS=(-sS --fail --max-time 15 -X POST -H "Content-Type: application/json")
    if [ -n "${DR_ALERT_WEBHOOK_HEADER:-}" ]; then
      CURL_ARGS+=(-H "${DR_ALERT_WEBHOOK_HEADER}")
    fi
    if curl "${CURL_ARGS[@]}" --data "${PAYLOAD_JSON}" "${DR_ALERT_WEBHOOK_URL}" >/dev/null 2>&1; then
      echo "[${STAMP_UTC}] External webhook alert delivered for ${FAILED_UNIT}."
      SENT_EXTERNAL=$((SENT_EXTERNAL + 1))
    else
      echo "[${STAMP_UTC}] ERROR: Failed to deliver external webhook alert for ${FAILED_UNIT}." >&2
      EXT_ERRORS=$((EXT_ERRORS + 1))
    fi
  fi
fi

# Transport 2: Telegram Bot API (direct or via DR_ALERT_TELEGRAM_API_BASE relay)
if [ -n "${DR_ALERT_TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${DR_ALERT_TELEGRAM_CHAT_ID:-}" ]; then
  TG_BASE="${DR_ALERT_TELEGRAM_API_BASE:-https://api.telegram.org}"
  TG_BASE="${TG_BASE%/}"
  TG_BODY="$(printf '%s' "${PAYLOAD_JSON}" | python3 -c '
import json, sys
chat_id = sys.argv[1]
payload = json.load(sys.stdin)
print(json.dumps({
    "chat_id": chat_id,
    "text": payload["text"][:3900],
    "disable_web_page_preview": True,
}))
' "${DR_ALERT_TELEGRAM_CHAT_ID}")"
  if curl -sS --fail --max-time 15 -X POST \
    -H "Content-Type: application/json" \
    --data "${TG_BODY}" \
    "${TG_BASE}/bot${DR_ALERT_TELEGRAM_BOT_TOKEN}/sendMessage" >/dev/null 2>&1; then
    echo "[${STAMP_UTC}] Telegram alert delivered for ${FAILED_UNIT}."
    SENT_EXTERNAL=$((SENT_EXTERNAL + 1))
  else
    echo "[${STAMP_UTC}] ERROR: Failed to deliver Telegram alert for ${FAILED_UNIT}." >&2
    EXT_ERRORS=$((EXT_ERRORS + 1))
  fi
fi

if [ "${SENT_EXTERNAL}" -gt 0 ]; then
  printf '%s\n' "${NOW_EPOCH}" > "${COOLDOWN_FILE}" 2>/dev/null || true
elif [ "${EXT_ERRORS}" -eq 0 ]; then
  echo "[${STAMP_UTC}] No external alert transport configured (DR_ALERT_WEBHOOK_URL / DR_ALERT_TELEGRAM_*); incident recorded in ${ALERT_LOG_FILE}."
fi

[ "${EXT_ERRORS}" -eq 0 ]
