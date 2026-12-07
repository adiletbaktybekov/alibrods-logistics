#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — DR VM Security & Configuration Verification Script
# Run on Ubuntu 24.04 DR VPS after cloud-init & systemd setup.
# ==============================================================================
set -euo pipefail

PASS=0
FAIL=0

check() {
  local label="$1"
  shift
  if "$@"; then
    echo "[PASS] ${label}"
    PASS=$((PASS + 1))
  else
    echo "[FAIL] ${label}"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== AliBros DR VM Security Audit ==="

# 1. PG 18 client & server versions
check "pg_dump major version >= 18" bash -c 'v=$(pg_dump --version | sed -nE "s/.* ([0-9]+)\.[0-9]+.*/\1/p"); [ -n "$v" ] && [ "$v" -ge 18 ]'
check "pg_restore major version >= 18" bash -c 'v=$(pg_restore --version | sed -nE "s/.* ([0-9]+)\.[0-9]+.*/\1/p"); [ -n "$v" ] && [ "$v" -ge 18 ]'

# 2. Firewall (UFW active, deny incoming, SSH limited)
check "UFW active with default deny incoming" bash -c 'ufw status verbose | grep -q "Status: active" && ufw status verbose | grep -q "deny (incoming)"'
check "UFW SSH 22/tcp rate-limited" bash -c 'ufw status | grep -Eq "22/tcp.*LIMIT"'

# 3. PostgreSQL & PgBouncer strictly bound to 127.0.0.1 (no 0.0.0.0 or [::] in Local Address column)
check "PostgreSQL 5432 NOT listening on 0.0.0.0 or [::]" bash -c '! ss -lnt | awk "\$4 ~ /:5432\$/ {print \$4}" | grep -Eq "^(0\.0\.0\.0|\*|\[::\]):"'
check "PostgreSQL 5432 listening on 127.0.0.1" bash -c 'ss -lnt | awk "\$4 == \"127.0.0.1:5432\"" | grep -q .'
check "PgBouncer 6432 NOT listening on 0.0.0.0 or [::]" bash -c '! ss -lnt | awk "\$4 ~ /:6432\$/ {print \$4}" | grep -Eq "^(0\.0\.0\.0|\*|\[::\]):"'

# 4. Env file permissions & STANDBY_WRITE_ENABLED=false
check "/etc/alibros-dr/backup.env exists with mode 600" bash -c '[ -f /etc/alibros-dr/backup.env ] && [ "$(stat -c %a /etc/alibros-dr/backup.env)" = "600" ]'
check "STANDBY_WRITE_ENABLED=false enforced in backup.env" bash -c 'grep -Eq "^STANDBY_WRITE_ENABLED=false$" /etc/alibros-dr/backup.env'

# 5. systemd timers & failure alerting enabled
check "alibros-dr-backup-10m.timer enabled & active" bash -c 'systemctl is-enabled --quiet alibros-dr-backup-10m.timer && systemctl is-active --quiet alibros-dr-backup-10m.timer'
check "alibros-dr-backup-daily.timer enabled & active" bash -c 'systemctl is-enabled --quiet alibros-dr-backup-daily.timer && systemctl is-active --quiet alibros-dr-backup-daily.timer'
check "alibros-dr-freshness.timer enabled & active" bash -c 'systemctl is-enabled --quiet alibros-dr-freshness.timer && systemctl is-active --quiet alibros-dr-freshness.timer'
check "OnFailure alert handler wired on DR services" bash -c 'grep -q "^OnFailure=alibros-dr-notify-failure@%n.service$" /etc/systemd/system/alibros-dr-backup-10m.service && grep -q "^OnFailure=alibros-dr-notify-failure@%n.service$" /etc/systemd/system/alibros-dr-backup-daily.service && grep -q "^OnFailure=alibros-dr-notify-failure@%n.service$" /etc/systemd/system/alibros-dr-freshness.service'

echo "=== Summary: PASS=${PASS}, FAIL=${FAIL} ==="
[ "${FAIL}" -eq 0 ]
