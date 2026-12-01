#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Yandex Cloud API Gateway & Certificate Manager Setup
# Target Custom Domain: ru.alibros.ru
# ==============================================================================
# SAFETY:
# - Does NOT touch Production Vercel, Production Neon, or www.alibros.ru.
# - Does NOT modify Timeweb DNS automatically; outputs exact DNS records.
# - Verifies IAM containerInvoker binding before deploying API Gateway.
# - Run ONLY after approving Yandex Cloud resources and configuring `yc` CLI.
# ==============================================================================
set -euo pipefail

FOLDER_ID="${YC_FOLDER_ID:-b1gao6uj4t901fd35nlp}"
CONTAINER_ID="${YC_CONTAINER_ID:-bbau3hrfpjkbl4hngp6d}"
SERVICE_ACCOUNT_ID="${YC_SERVICE_ACCOUNT_ID:-aje2i8edhq9t6vqpm18c}"
DOMAIN="${RU_DOMAIN:-ru.alibros.ru}"
CERT_NAME="${YC_CERT_NAME:-alibros-ru-cert}"
GW_NAME="${YC_GW_NAME:-alibros-ru-gateway}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v yc >/dev/null 2>&1; then
  echo "ERROR: yc CLI is not installed. Install from https://yandex.cloud/docs/cli/quickstart"
  exit 1
fi

echo "=== Step 0: Verify IAM Role serverless-containers.containerInvoker ==="
HAS_INVOKER="$(
  {
    yc serverless container list-access-bindings --id "${CONTAINER_ID}" --format json 2>/dev/null || echo "[]"
    yc resource-manager folder list-access-bindings --id "${FOLDER_ID}" --format json 2>/dev/null || echo "[]"
  } | node -e "
    const chunks = require('fs').readFileSync(0,'utf8').trim().split('\n');
    let bindings = [];
    for (const raw of chunks) {
      try {
        const parsed = JSON.parse(raw);
        if (Array.isArray(parsed)) bindings = bindings.concat(parsed);
      } catch {}
    }
    const sa = '${SERVICE_ACCOUNT_ID}';
    const ok = bindings.some(b =>
      b?.subject?.id === sa &&
      ['serverless-containers.containerInvoker', 'serverless-containers.editor', 'serverless-containers.admin', 'editor', 'admin'].includes(b?.role_id)
    );
    console.log(ok ? 'yes' : 'no');
  "
)"

if [ "${HAS_INVOKER}" != "yes" ]; then
  echo "ERROR: Service account ${SERVICE_ACCOUNT_ID} lacks 'serverless-containers.containerInvoker' on container ${CONTAINER_ID} (or folder ${FOLDER_ID})."
  echo "Without this role, API Gateway will return HTTP 403 Forbidden."
  echo "Grant it explicitly and re-run:"
  echo "  yc serverless container add-access-binding --id ${CONTAINER_ID} --role serverless-containers.containerInvoker --service-account-id ${SERVICE_ACCOUNT_ID}"
  exit 1
fi
echo "OK: Service account ${SERVICE_ACCOUNT_ID} has containerInvoker permission."

echo ""
echo "=== Step 1: Request/Inspect Let's Encrypt Certificate for ${DOMAIN} ==="
CERT_ID="$(yc certificate-manager certificate list --folder-id "${FOLDER_ID}" --format json \
  | node -e "const a=JSON.parse(require('fs').readFileSync(0,'utf8')); const f=a.find(c=>c.name==='${CERT_NAME}'); console.log(f?f.id:'');")"

if [ -z "${CERT_ID}" ]; then
  echo "Creating Let's Encrypt certificate '${CERT_NAME}' for ${DOMAIN} (DNS challenge)..."
  CERT_ID="$(yc certificate-manager certificate request \
    --folder-id "${FOLDER_ID}" \
    --name "${CERT_NAME}" \
    --domains "${DOMAIN}" \
    --challenge dns \
    --format json | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).id)")"
fi

echo "Certificate ID: ${CERT_ID}"
CERT_JSON="$(yc certificate-manager certificate get --id "${CERT_ID}" --full --format json)"
CERT_STATUS="$(echo "${CERT_JSON}" | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).status || 'UNKNOWN')")"
echo "Certificate status: ${CERT_STATUS}"

echo "DNS validation records from Certificate Manager:"
echo "${CERT_JSON}" | node -e "
  const c = JSON.parse(require('fs').readFileSync(0,'utf8'));
  const challenges = c.challenges || [];
  let found = false;
  for (const ch of challenges) {
    if (ch.dns_challenge) {
      found = true;
      console.log('  Type:  ' + (ch.dns_challenge.type || 'UNKNOWN'));
      console.log('  Name:  ' + (ch.dns_challenge.name || 'UNKNOWN'));
      console.log('  Value: ' + (ch.dns_challenge.value || 'UNKNOWN'));
    }
  }
  if (!found) {
    console.log('  (No active DNS challenge records; status=' + (c.status || 'UNKNOWN') + ')');
  }
"

echo ""
echo "=== Step 2: Render & Deploy API Gateway '${GW_NAME}' ==="
RENDERED_SPEC="$(mktemp /tmp/apigw-ru-alibros.XXXXXX.yaml)"
trap 'rm -f "${RENDERED_SPEC}"' EXIT

sed -e "s|\${CONTAINER_ID}|${CONTAINER_ID}|g" \
    -e "s|\${SERVICE_ACCOUNT_ID}|${SERVICE_ACCOUNT_ID}|g" \
    "${SCRIPT_DIR}/apigw-ru-alibros.yaml" > "${RENDERED_SPEC}"

GW_ID="$(yc serverless api-gateway list --folder-id "${FOLDER_ID}" --format json \
  | node -e "const a=JSON.parse(require('fs').readFileSync(0,'utf8')); const f=a.find(g=>g.name==='${GW_NAME}'); console.log(f?f.id:'');")"

if [ -z "${GW_ID}" ]; then
  echo "Creating API Gateway '${GW_NAME}'..."
  yc serverless api-gateway create \
    --folder-id "${FOLDER_ID}" \
    --name "${GW_NAME}" \
    --spec "${RENDERED_SPEC}"
else
  echo "Updating API Gateway '${GW_NAME}' (${GW_ID})..."
  yc serverless api-gateway update \
    --folder-id "${FOLDER_ID}" \
    --name "${GW_NAME}" \
    --spec "${RENDERED_SPEC}"
fi

GW_JSON="$(yc serverless api-gateway get --folder-id "${FOLDER_ID}" --name "${GW_NAME}" --format json)"
GW_DOMAIN="$(echo "${GW_JSON}" | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).domain)")"

echo ""
echo "=== Step 3: Attach Custom Domain (requires Certificate status = ISSUED) ==="
if [ "${CERT_STATUS}" = "ISSUED" ]; then
  ALREADY_ATTACHED="$(echo "${GW_JSON}" | node -e "
    const g = JSON.parse(require('fs').readFileSync(0,'utf8'));
    const domains = g.attached_domains || [];
    console.log(domains.some(d => d.domain === '${DOMAIN}') ? 'yes' : 'no');
  ")"
  if [ "${ALREADY_ATTACHED}" = "yes" ]; then
    echo "Custom domain ${DOMAIN} is already attached to ${GW_NAME}."
  else
    echo "Attaching custom domain ${DOMAIN} to ${GW_NAME}..."
    yc serverless api-gateway add-domain \
      --folder-id "${FOLDER_ID}" \
      --name "${GW_NAME}" \
      --domain "${DOMAIN}" \
      --certificate-id "${CERT_ID}"
    echo "Custom domain ${DOMAIN} attached to ${GW_NAME}."
  fi
else
  echo "Certificate status is '${CERT_STATUS}' (not ISSUED yet)."
  echo "Add the exact DNS validation record printed above in Timeweb DNS, wait for ISSUED, then re-run this script."
fi

echo ""
echo "=== Required Traffic DNS Record in Timeweb ==="
echo "Type:  CNAME"
echo "Host:  ru"
echo "Value: ${GW_DOMAIN}."
echo "=============================================="
