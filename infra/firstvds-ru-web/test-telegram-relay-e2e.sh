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

# Pure Python HTTP helper: keeps TELEGRAM_RELAY_SECRET strictly in env (never in argv).
export TELEGRAM_RELAY_URL TELEGRAM_RELAY_SECRET BOT_ROLE TEST_TELEGRAM_CHAT_ID="${TEST_TELEGRAM_CHAT_ID:-}"
python3 - <<'PY'
import json, os, sys, time, urllib.error, urllib.request

relay_url = os.environ["TELEGRAM_RELAY_URL"]
relay_secret = os.environ["TELEGRAM_RELAY_SECRET"]
bot_role = os.environ["BOT_ROLE"]
test_chat_id = os.environ.get("TEST_TELEGRAM_CHAT_ID", "").strip()
now_ms = str(int(time.time() * 1000))
idem_key = f"e2e-relay-verify-{now_ms}"

def post_relay(body_dict, include_auth=True, extra_headers=None, timeout=15):
    headers = {"Content-Type": "application/json"}
    if include_auth:
        headers["Authorization"] = f"Bearer {relay_secret}"
        headers["X-Relay-Timestamp"] = now_ms
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(
        relay_url,
        data=json.dumps(body_dict).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, dict(resp.headers.items()), resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers.items()), e.read().decode("utf-8", "replace")

print("=== 1. Security Check: Unauthorized request (no Bearer) -> expect HTTP 401 ===")
code, _, _ = post_relay({"bot": bot_role, "method": "getMe", "params": {}}, include_auth=False, timeout=10)
print(f"  HTTP {code}")
if code != 401:
    sys.exit(f"FAIL: Expected 401, got {code}")

print("=== 2. Security Check: Disallowed method (setWebhook) -> expect HTTP 400 ===")
code, _, _ = post_relay({"bot": bot_role, "method": "setWebhook", "params": {}}, include_auth=True, timeout=10)
print(f"  HTTP {code}")
if code != 400:
    sys.exit(f"FAIL: Expected 400, got {code}")

print("=== 3. Functional Check: Authenticated getMe via Relay -> expect HTTP 200 ===")
code, _, body = post_relay({"bot": bot_role, "method": "getMe", "params": {}}, include_auth=True, timeout=15)
print(f"  HTTP {code} body={body}")
if code != 200:
    sys.exit(f"FAIL: getMe failed (HTTP {code})")
parsed = json.loads(body)
if not parsed.get("ok"):
    sys.exit("FAIL: getMe returned ok!=true")

if test_chat_id:
    print("=== 4. Functional Check: sendMessage to TEST_TELEGRAM_CHAT_ID + Idempotency Replay ===")
    payload = {
        "bot": bot_role,
        "method": "sendMessage",
        "params": {
            "chat_id": test_chat_id,
            "text": f"[AliBros RU Edge E2E] Relay test OK ({now_ms})",
        },
    }
    c1, _, _ = post_relay(payload, include_auth=True, extra_headers={"X-Idempotency-Key": idem_key})
    print(f"  First send HTTP {c1}")
    if c1 != 200:
        sys.exit(f"FAIL: sendMessage failed (HTTP {c1})")

    c2, hdrs2, _ = post_relay(payload, include_auth=True, extra_headers={"X-Idempotency-Key": idem_key})
    replayed = next((v for k, v in hdrs2.items() if k.lower() == "x-relay-replayed"), "<missing>")
    print(f"  Replay HTTP {c2}, X-Relay-Replayed: {replayed}")
    if c2 != 200 or replayed.lower() != "true":
        sys.exit(f"FAIL: Idempotency replay expected HTTP 200 + X-Relay-Replayed: true (got {c2}, {replayed})")
else:
    print("=== 4. Skipped sendMessage (set TEST_TELEGRAM_CHAT_ID to test real delivery to a test chat) ===")

print("[PASS] Telegram Relay E2E verification complete.")
PY
