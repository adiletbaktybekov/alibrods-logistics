# AliBros Logistics — PostgreSQL 18 Disaster Recovery Runbook

> **Совместимость:** Production Neon (`ep-restless-wave-b9k0ye9q`, **PostgreSQL 18.7**) и изолированный Staging Neon (`ep-soft-silence-bgbl1fpn`, **PostgreSQL 18.7**).  
> **Политика безопасности:** Никакого авто-failover, никакого подключения к Production без явного согласования владельца, `STANDBY_WRITE_ENABLED=false` по умолчанию.

---

## 1. Создание Cloudflare R2 Bucket и least-privilege API Token

1. Откройте **Cloudflare Dashboard → R2 Object Storage**:
   - Нажмите **Create bucket** → имя: **`alibros-dr-backups`** (регион: **Eastern Europe (EEUR)** или **Automatic**).
2. Примените политику retention (`24 часа` для 10-минутных дампов, `30 дней` для ежедневных):
   - В настройках bucket `alibros-dr-backups` → **Settings → Object lifecycle rules** добавьте правила из `infra/yandex-cloud/db/r2-lifecycle-policy.json` (или примените через AWS CLI):
     ```bash
     aws s3api put-bucket-lifecycle-configuration \
       --bucket alibros-dr-backups \
       --lifecycle-configuration file://infra/yandex-cloud/db/r2-lifecycle-policy.json \
       --endpoint-url "https://<CLOUDFLARE_ACCOUNT_ID>.r2.cloudflarestorage.com"
     ```
3. Создайте отдельный API Token (**R2 → Manage R2 API Tokens → Create API Token**):
   - **Token name:** `alibros-dr-backups-rw`
   - **Permissions:** `Object Read & Write`
   - **Specify bucket(s):** **только** `alibros-dr-backups` (не выдавать доступ к bucket с фото клиентов!).
   - Сохраните `Access Key ID`, `Secret Access Key` и `Endpoint` (`https://<ACCOUNT_ID>.r2.cloudflarestorage.com`) напрямую в `/etc/alibros-dr/backup.env` (`chmod 600`) на DR VPS — **не пересылайте секреты в чат и не коммитьте в Git**.

---

## 2. Развёртывание DR VPS (Ubuntu 24.04 + PostgreSQL 18)

После явного утверждения бюджета запустите GitHub Actions workflow **`.github/workflows/provision-ru-pg18-vm.yml`** (или локально `infra/yandex-cloud/db/provision-ru-pg18-vm.sh`):
- Параметры VM: **Ubuntu 24.04 LTS**, **2 vCPU (20%)**, **2 GB RAM**, **30 GB disk**, **PostgreSQL 18 + PgBouncer** (устанавливается из официального PGDG-репозитория `cloud-init-pg18.yaml`).
- Безопасность по умолчанию:
  - PostgreSQL (`5432`) и PgBouncer (`6432`) слушают **только `127.0.0.1`**;
  - `ufw default deny incoming`, `ufw limit 22/tcp`;
  - PgBouncer остаётся выключенным до ручной настройки ролей.

---

## 3. Настройка systemd-таймеров (10 мин + daily) и проверка безопасности на VM

На DR VPS (по SSH):
```bash
sudo ./infra/yandex-cloud/db/systemd/install-systemd-timers.sh
sudo nano /etc/alibros-dr/backup.env   # заполнить R2 и Staging SOURCE_DATABASE_URL, оставить STANDBY_WRITE_ENABLED=false
sudo chmod 600 /etc/alibros-dr/backup.env
sudo /usr/local/bin/alibros-verify-dr-vm-security.sh
```

---

## 4. Тестовый Staging-цикл: Backup → R2 SHA256 → Restore на DR VPS

1. Выполните ручной прогон Staging-бэкапа (проверяет `pg_dump 18`, локальный `pg_restore`, загрузку в R2 и повторное скачивание с проверкой SHA-256):
   ```bash
   sudo bash -c 'set -a; source /etc/alibros-dr/backup.env; set +a; BACKUP_TIER=10m /usr/local/bin/alibros-backup-ru-pg18.sh'
   ```
2. Выполните реальное восстановление последнего Staging-бэкапа из R2 на DR VPS:
   ```bash
   sudo bash -c 'set -a; source /etc/alibros-dr/backup.env; set +a; TARGET_RESTORE_DB=alibros_r2_restore_verify /usr/local/bin/alibros-restore-from-r2-pg18.sh'
   ```
3. Убедитесь, что скрипт вывел `SHA256 verified` и `TABLES=20`, `INDEXES=89`, `FKS=20`, `USERS=1|WAREHOUSES=12|ORDERS=0`.

---

## 5. Сценарий аварийного восстановления Production (ТОЛЬКО вручную по решению владельца)

> **Никакого автоматического переключения!** Выполняется только при подтверждённой длительной недоступности Neon EU Production.

1. **Зафиксировать инцидент и остановить запись в Neon (fencing):** убедиться, что Neon недоступен или приостановлен, чтобы исключить split-brain.
2. **Восстановить последний верифицированный Production-дамп из R2** (`pg18-backups/prod/10m/` или `daily/`):
   ```bash
   sudo bash -c 'set -a; source /etc/alibros-dr/backup.env; set +a; DR_BACKUP_PREFIX=pg18-backups/prod/10m TARGET_RESTORE_DB=alibros_ru_dr /usr/local/bin/alibros-restore-from-r2-pg18.sh'
   ```
3. **Проверить целостность данных:** сверить количество записей `users`, `orders`, `warehouses` и максимальный `"createdAt"` в `orders`.
4. **Включить доступ для резервного приложения** (PgBouncer + `alibros_ru_app`, перевести `STANDBY_WRITE_ENABLED=true` только в момент переключения).
5. **Переключить трафик** (Vercel/RU API Gateway + Telegram webhooks через `switch-telegram-webhooks.sh`) и проверить `GET /api/health` (`database: "connected"`).
6. **После восстановления Neon EU:** выполнить контролируемый failback через `infra/yandex-cloud/db/failback-ru-to-eu.sh` с проверкой целостности.
