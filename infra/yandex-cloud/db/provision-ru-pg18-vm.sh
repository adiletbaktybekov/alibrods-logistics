#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Provision Independent RU Standby PostgreSQL 18 VM
# Matches Production Neon PostgreSQL 18.7 (pg_dump/pg_restore 18 compatible)
# SAFETY: Run ONLY after explicit budget approval by the owner.
# ==============================================================================
set -euo pipefail

FOLDER_ID="${YC_FOLDER_ID:-b1gao6uj4t901fd35nlp}"
ZONE="${YC_ZONE:-ru-central1-a}"
VM_NAME="${YC_PG_VM_NAME:-alibros-ru-pg18-standby}"
SUBNET_NAME="${YC_SUBNET_NAME:-default-ru-central1-a}"
DISK_SIZE_GB="${YC_PG_DISK_GB:-30}"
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
  echo "ERROR: Invalid SSH public key format in ${SSH_PUB_KEY}."
  exit 1
fi

EXISTING_VM="$(yc compute instance list --folder-id "${FOLDER_ID}" --format json \
  | node -e "const a=JSON.parse(require('fs').readFileSync(0,'utf8')); const f=a.find(i=>i.name==='${VM_NAME}'); console.log(f ? f.id : '');")"

if [ -n "${EXISTING_VM}" ]; then
  echo "VM '${VM_NAME}' already exists (id=${EXISTING_VM}). Skipping creation to prevent duplicates."
  exit 0
fi

RENDERED_CLOUD_INIT="$(mktemp /tmp/alibros-cloud-init-pg18.XXXXXX.yaml)"
trap 'rm -f "${RENDERED_CLOUD_INIT}"' EXIT
cat "${SCRIPT_DIR}/cloud-init-pg18.yaml" > "${RENDERED_CLOUD_INIT}"
cat <<EOF >> "${RENDERED_CLOUD_INIT}"

users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${KEY_CONTENT}
EOF

echo "=== Provisioning VM '${VM_NAME}' (2 vCPU 20%, 2 GB RAM, ${DISK_SIZE_GB} GB disk, PG 18) ==="
yc compute instance create \
  --folder-id "${FOLDER_ID}" \
  --name "${VM_NAME}" \
  --zone "${ZONE}" \
  --cores 2 \
  --core-fraction 20 \
  --memory 2GB \
  --create-boot-disk "image-folder-id=standard-images,image-family=ubuntu-2404-lts-oslogin,size=${DISK_SIZE_GB}GB,type=network-hdd" \
  --network-interface "subnet-name=${SUBNET_NAME},nat-ip-version=ipv4" \
  --metadata-from-file "user-data=${RENDERED_CLOUD_INIT}"

echo "=== VM '${VM_NAME}' created. Next steps (after explicit approval): ==="
echo "  1. Verify 'pg_dump --version' reports 18.x on VM."
echo "  2. Configure roles 'alibros_ru_app' and 'alibros_sync' and /etc/pgbouncer/userlist.txt."
echo "  3. Configure systemd timers for sync-neon-to-ru.sh (every 10 min) and backup-ru-pg18.sh (10m + daily)."
