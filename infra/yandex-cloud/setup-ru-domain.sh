#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Yandex Cloud API Gateway & Certificate Manager Setup
# Target Custom Domain: ru.alibros.ru
# ==============================================================================
# SAFETY:
# - Does NOT touch Production Vercel, Production Neon, or www.alibros.ru.
# - Does NOT modify Timeweb DNS automatically; outputs exact DNS records.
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
echo "Check DNS challenge record (add this CNAME in Timeweb DNS if status is VALIDATING):"
yc certificate-manager certificate get --id "${CERT_ID}" --full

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

GW_DOMAIN="$(yc serverless api-gateway get --folder-id "${FOLDER_ID}" --name "${GW_NAME}" --format json \
  | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).domain)")"

echo ""
echo "=== Step 3: Attach Custom Domain (requires Certificate status = ISSUED) ==="
CERT_STATUS="$(yc certificate-manager certificate get --id "${CERT_ID}" --format json \
  | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).status)")"

if [ "${CERT_STATUS}" = "ISSUED" ]; then
  yc serverless api-gateway add-domain \
    --folder-id "${FOLDER_ID}" \
    --name "${GW_NAME}" \
    --domain "${DOMAIN}" \
    --certificate-id "${CERT_ID}" || true
  echo "Custom domain ${DOMAIN} attached to ${GW_NAME}."
else
  echo "Certificate status is '${CERT_STATUS}' (not ISSUED yet)."
  echo "Add the _acme-challenge CNAME in Timeweb DNS, wait for ISSUED, then re-run this script."
fi

echo ""
echo "=== Required DNS Record in Timeweb ==="
echo "Type:  CNAME"
echo "Host:  ru"
echo "Value: ${GW_DOMAIN}."
echo "======================================"
