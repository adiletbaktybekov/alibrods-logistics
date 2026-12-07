# AliBros Logistics — PostgreSQL 18 Disaster Recovery Runbook

> **Совместимость:** Production Neon (`ep-restless-wave-b9k0ye9q`, **PostgreSQL 18.7**) и изолированный Staging Neon (`ep-soft-silence-bgbl1fpn`, **PostgreSQL 18.7**).  
> **Политика безопасности:** Никакого авто-failover, никакого подключения к Production без явного согласования владельца, `STANDBY_WRITE_ENABLED=false` по умолчанию.

---

## 1. Создание Cloudflare R2 Bucket и least-privilege API Token

1. Откройте **Cloudflare Dashboard → R2 Object Storage**:
   - Нажмите **Create bucket** → имя: **`alibros-dr-backups`** (регион: **Eastern Europe (EEUR)** или **Automatic**).
2. Примените политику retention (`24 часа` для 10-минутных дампов, `30 дней` для ежедневных, `1 день` на очистку незавершённых multipart-загрузок):
   - В настройках bucket `alibros-dr-backups` → **Settings → Object lifecycle rules** добавьте 5 правил из `infra/yandex-cloud/db/r2-lifecycle-policy.json` **или** примените безопасно локально через скрипт (требуется временный Admin Read & Write R2-токен, **не** сохраняйте Admin-токен на VPS):
     ```bash
     ./infra/yandex-cloud/db/configure-r2-lifecycle.sh --dry-run
     ./infra/yandex-cloud/db/configure-r2-lifecycle.sh --check
     ./infra/yandex-cloud/db/configure-r2-lifecycle.sh --apply
     ```
3. Создайте отдельный API Token (**R2 → Manage R2 API Tokens → Create API Token**):
   - **Token name:** `alibros-dr-backups-rw`
   - **Permissions:** `Object Read & Write`
   - **Specify bucket(s):** **только** `alibros-dr-backups` (не выдавать доступ к bucket с фото клиентов!).
   - Сохраните `Access Key ID`, `Secret Access Key` и `Endpoint` (`https://<ACCOUNT_ID>.r2.cloudflarestorage.com`) напрямую в `/etc/alibros-dr/backup.env` (`chmod 600`) на DR VPS — **не пересылайте секреты в чат и не коммитьте в Git**.

---

## 2. Развёртывание и конфигурация DR VPS (Ubuntu 24.04 + PostgreSQL 18.7)

### Текущий проверенный Staging DR VPS
- **IP:** `141.133.190.68` (SSH по ED25519-ключу, UFW: `default deny incoming`, `22/tcp LIMIT`)
- **OS / Ресурсы:** Ubuntu 24.04.5 LTS, 1 vCPU, 2 GB RAM (+ 900 MB swap), 60 GB SSD
- **PostgreSQL:** 18.7 (`listen_addresses = 'localhost'`, порт `5432` только на `127.0.0.1`, `scram-sha-256`, `shared_buffers = 256MB`, `max_connections = 30`)
- **Инструменты:** AWS CLI v2 (`2.43.3`), `pg_dump`/`pg_restore`/`psql` 18.7, Python 3.12, `flock`

*(Для альтернативного развёртывания в Yandex Cloud сохранены `.github/workflows/provision-ru-pg18-vm.yml`, `infra/yandex-cloud/db/provision-ru-pg18-vm.sh` и `cloud-init-pg18.yaml`.)*

---

## 3. Настройка systemd-таймеров (10 мин + daily), retention и проверка безопасности на VM

На DR VPS (по SSH):
```bash
sudo ./infra/yandex-cloud/db/systemd/install-systemd-timers.sh
sudo nano /etc/alibros-dr/backup.env   # заполнить R2 и Staging SOURCE_DATABASE_URL, оставить STANDBY_WRITE_ENABLED=false
sudo chmod 600 /etc/alibros-dr/backup.env
sudo /usr/local/bin/alibros-verify-dr-vm-security.sh
```

> **Важно по `/etc/alibros-dr/backup.env`:**
> - **НЕ задавайте** `DR_BACKUP_PREFIX` и `BACKUP_TIER` внутри `/etc/alibros-dr/backup.env` — иначе оба systemd-сервиса будут писать в один и тот же префикс. Без них `alibros-dr-backup-10m.service` автоматически пишет в `pg18-backups/<env>/10m/`, а `alibros-dr-backup-daily.service` — в `pg18-backups/<env>/daily/`.
> - `RU_ADMIN_DATABASE_URL` на VPS должен указывать на локальный PostgreSQL 18 (`postgresql://postgres:<LOCAL_PG18_PASS>@127.0.0.1:5432/postgres`).
> - `STANDBY_WRITE_ENABLED=false` и `ALLOW_PRODUCTION_BACKUP=false` обязательны для Staging.

### Двухуровневый Retention (24 часа для `10m`, 30 дней для `daily`)
1. **Bucket-level (Cloudflare R2 Dashboard):** правила из `infra/yandex-cloud/db/r2-lifecycle-policy.json` (`Days: 1` для `10m/`, `Days: 30` для `daily/`). Примечание: least-privilege токен `alibros-dr-backups-rw` (`Object Read & Write`) намеренно не имеет прав на `Get/PutBucketLifecycleConfiguration` — это настраивается владельцем в Cloudflare Dashboard.
2. **Client-side defense-in-depth (`backup-ru-pg18.sh`):** после успешной загрузки и SHA-256 round-trip верификации новой копии скрипт автоматически удаляет устаревшие пары `.dump` + `.dump.sha256` старше `24h` (`10m`) / `720h` (`daily`) в текущем префиксе, **гарантированно сохраняя не менее `MIN_KEEP_BACKUPS=2` последних копий**.

### Мониторинг свежести бэкапов и уведомления при сбоях
- **Мониторинг свежести (`alibros-dr-freshness.timer`, каждые 15 мин):** запускает `/usr/local/bin/alibros-check-r2-backup-freshness.sh`, проверяя наличие, непустой размер (`>= 1024 B`), наличие `.sha256` и возраст последних дампов в R2 (`<= 30 мин` для `10m`, `<= 26 часов` для `daily`). При нарушении SLA завершается с кодом `1` и автоматически вызывает обработчик сбоев.
- **Уведомления при сбоях (`OnFailure=alibros-dr-notify-failure@%n.service`):** подключены ко всем трём сервисам (`10m`, `daily`, `freshness`).
  - Всегда записывают санитизированный инцидент (без паролей, токенов и URI) в `/var/log/alibros-dr/alerts.log` и `journald`.
  - Поддерживают внешнюю доставку через `DR_ALERT_WEBHOOK_URL` (JSON POST + опциональный `DR_ALERT_WEBHOOK_HEADER`) или `DR_ALERT_TELEGRAM_BOT_TOKEN` + `DR_ALERT_TELEGRAM_CHAT_ID` (+ `DR_ALERT_TELEGRAM_API_BASE` для relay-прокси, т.к. прямой доступ к `api.telegram.org` с российского VPS недоступен).
  - Встроен антиспам-cooldown (`DR_ALERT_COOLDOWN_SEC=900` сек на каждый упавший юнит).

### Мониторинг и диагностика на VPS
```bash
systemctl list-timers --all 'alibros-dr-*'
journalctl -u alibros-dr-backup-10m.service -n 30 --no-pager
journalctl -u alibros-dr-backup-daily.service -n 30 --no-pager
journalctl -u alibros-dr-freshness.service -n 20 --no-pager
tail -n 30 /var/log/alibros-dr/alerts.log
/usr/local/bin/alibros-verify-dr-vm-security.sh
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
