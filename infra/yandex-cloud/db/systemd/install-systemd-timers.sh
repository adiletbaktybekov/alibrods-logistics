#!/usr/bin/env bash
# ==============================================================================
# Install AliBros DR PG18 Backup Scripts & systemd Timers on Ubuntu 24.04 VM
# ==============================================================================
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Run as root (sudo)."
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

install -d -m 0700 /etc/alibros-dr
install -m 0755 "${DB_DIR}/backup-ru-pg18.sh" /usr/local/bin/alibros-backup-ru-pg18.sh
install -m 0755 "${DB_DIR}/restore-from-r2-pg18.sh" /usr/local/bin/alibros-restore-from-r2-pg18.sh
install -m 0755 "${DB_DIR}/verify-dr-vm-security.sh" /usr/local/bin/alibros-verify-dr-vm-security.sh

if [ ! -f /etc/alibros-dr/backup.env ]; then
  install -m 0600 "${SCRIPT_DIR}/alibros-dr-env.example" /etc/alibros-dr/backup.env
fi
chmod 0600 /etc/alibros-dr/backup.env

install -m 0644 "${SCRIPT_DIR}/alibros-dr-backup-10m.service" /etc/systemd/system/
install -m 0644 "${SCRIPT_DIR}/alibros-dr-backup-10m.timer" /etc/systemd/system/
install -m 0644 "${SCRIPT_DIR}/alibros-dr-backup-daily.service" /etc/systemd/system/
install -m 0644 "${SCRIPT_DIR}/alibros-dr-backup-daily.timer" /etc/systemd/system/

systemctl daemon-reload
systemd-analyze verify /etc/systemd/system/alibros-dr-backup-10m.service /etc/systemd/system/alibros-dr-backup-10m.timer
systemd-analyze verify /etc/systemd/system/alibros-dr-backup-daily.service /etc/systemd/system/alibros-dr-backup-daily.timer

if grep -qE '<(USER|PASS|LOCAL_PG18_PASS|CLOUDFLARE_ACCOUNT_ID|R2_ACCESS_KEY_ID|R2_SECRET_ACCESS_KEY)>' /etc/alibros-dr/backup.env; then
  echo "Units installed and verified, but /etc/alibros-dr/backup.env still contains placeholder values."
  echo "Next steps:"
  echo "  1. Populate /etc/alibros-dr/backup.env (keep chmod 600 and STANDBY_WRITE_ENABLED=false)"
  echo "  2. Run: sudo systemctl enable --now alibros-dr-backup-10m.timer alibros-dr-backup-daily.timer"
else
  systemctl enable --now alibros-dr-backup-10m.timer alibros-dr-backup-daily.timer
  echo "=== Active DR Timers ==="
  systemctl list-timers --all 'alibros-dr-*'
fi
