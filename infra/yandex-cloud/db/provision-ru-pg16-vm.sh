#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Provision Independent RU Standby PostgreSQL 16 VM
# ==============================================================================
# Estimated Monthly Cost (Yandex Cloud, Intel Ice Lake, ru-central1-a):
#   - 2 vCPU (20% core fraction) + 2 GB RAM : ~1 224 RUB/month
#   - 20 GB network-hdd                     : ~95 RUB/month
#   - 1 public IPv4                         : ~190 RUB/month
#   - Object Storage daily backups (~2 GB)  : ~10 RUB/month
#   TOTAL                                   : ~1 519 RUB/month (<= 2 000 RUB/month)
#
# SAFETY: Run ONLY after explicit budget approval by the owner.
# ==============================================================================
set -euo pipefail

FOLDER_ID="${YC_FOLDER_ID:-b1gao6uj4t901fd35nlp}"
ZONE="${YC_ZONE:-ru-central1-a}"
VM_NAME="${YC_PG_VM_NAME:-alibros-ru-pg16-standby}"
SUBNET_NAME="${YC_SUBNET_NAME:-default-ru-central1-a}"
SSH_PUB_KEY="${SSH_PUB_KEY:-$HOME/.ssh/id_ed25519.pub}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v yc >/dev/null 2>&1; then
  echo "ERROR: yc CLI is not installed."
  exit 1
fi

if [ ! -f "${SSH_PUB_KEY}" ]; then
  echo "ERROR: SSH public key not found at ${SSH_PUB_KEY}. Set SSH_PUB_KEY=/path/to/key.pub"
  exit 1
fi

KEY_CONTENT="$(tr -d '\r\n' < "${SSH_PUB_KEY}")"
if ! printf '%s' "${KEY_CONTENT}" | grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256) [A-Za-z0-9+/=]+( [A-Za-z0-9._@+-]+)?$'; then
  echo "ERROR: Invalid SSH public key format in ${SSH_PUB_KEY}. Expected single-line ssh-ed25519/ssh-rsa/ecdsa-sha2-nistp256 key."
  exit 1
fi

echo "=== Checking whether VM '${VM_NAME}' already exists in folder '${FOLDER_ID}' ==="
EXISTING_VM="$(yc compute instance list --folder-id "${FOLDER_ID}" --format json \
  | node -e "const a=JSON.parse(require('fs').readFileSync(0,'utf8')); const f=a.find(i=>i.name==='${VM_NAME}'); console.log(f ? f.id : '');")"

if [ -n "${EXISTING_VM}" ]; then
  echo "VM '${VM_NAME}' already exists (id=${EXISTING_VM}). Skipping creation to prevent duplicates."
  exit 0
fi

echo "=== Rendering temporary cloud-init user-data with operator SSH key ==="
RENDERED_CLOUD_INIT="$(mktemp /tmp/alibros-cloud-init.XXXXXX.yaml)"
chmod 600 "${RENDERED_CLOUD_INIT}"
trap 'rm -f "${RENDERED_CLOUD_INIT}"' EXIT

cat "${SCRIPT_DIR}/cloud-init-pg16.yaml" > "${RENDERED_CLOUD_INIT}"
{
  printf '\nusers:\n'
  printf '  - name: ubuntu\n'
  printf '    groups: sudo\n'
  printf '    shell: /bin/bash\n'
  printf '    sudo: "ALL=(ALL) NOPASSWD:ALL"\n'
  printf '    ssh_authorized_keys:\n'
  printf '      - "%s"\n' "${KEY_CONTENT}"
} >> "${RENDERED_CLOUD_INIT}"

echo "=== Provisioning Yandex Compute VM '${VM_NAME}' (2 vCPU 20%, 2 GB RAM, 20 GB HDD, 1 IPv4) ==="
yc compute instance create \
  --folder-id "${FOLDER_ID}" \
  --name "${VM_NAME}" \
  --zone "${ZONE}" \
  --platform standard-v3 \
  --cores 2 \
  --core-fraction 20 \
  --memory 2GB \
  --create-boot-disk image-folder-id=standard-images,image-family=ubuntu-2404-lts,size=20GB,type=network-hdd \
  --network-interface "subnet-name=${SUBNET_NAME},nat-ip-version=ipv4" \
  --metadata-from-file "user-data=${RENDERED_CLOUD_INIT}"

echo "VM '${VM_NAME}' created. Next steps:"
echo "  1. SSH into VM, create strong roles 'alibros_ru_app' (read-only in standby) and 'alibros_sync', configure /etc/pgbouncer/userlist.txt, then enable pgbouncer."
echo "  2. Keep PostgreSQL/PgBouncer on 127.0.0.1 (or internal VPC only); do NOT expose 5432/6432 publicly."
echo "  3. Configure systemd timers for infra/yandex-cloud/db/sync-neon-to-ru.sh (every 10 min) and backup-ru-pg16.sh (daily)."
