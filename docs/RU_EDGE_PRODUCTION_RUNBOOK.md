# AliBros Logistics — Final Production Switch & Auto-Rollback Runbook (RU Edge `https://ru.alibros.ru`)

> **Сервер:** FirstVDS VPS `141.133.190.68` (Ubuntu 24.04.5, 1 vCPU, 2 GB RAM + 2 GB `/swapfile` + 900 MB `zram0`, 60 GB SSD)  
> **Подтверждённая Production DB:** Neon Project `alibros-staging` (`wild-sea-86447159`), Branch `br-snowy-violet-b93o61cs`, Database `neondb`, Endpoint `ep-restless-wave-b9k0ye9q-pooler.c-7.eu-central-1.aws.neon.tech` (PostgreSQL 18.7, 23 таблицы, 6 миграций, `order_number_seq` существует, `last_value=9`).  
> **Изоляция:** Vercel Production (`https://www.alibros.ru`), Neon схема/миграции, DNS `alibros.ru`/`www.alibros.ru` и DR-контур (`/etc/alibros-dr/backup.env`, `ALLOW_PRODUCTION_BACKUP=false`, PostgreSQL 18.7) **не затрагиваются**.

---

## 1. Архитектура Active-Active и Fencing

| Параметр | Vercel Production (`www.alibros.ru`) | FirstVDS RU Edge (`ru.alibros.ru`) |
|---|---|---|
| **БД** | `ep-restless-wave-b9k0ye9q-pooler` / `neondb` | Та же самая `ep-restless-wave-b9k0ye9q-pooler` / `neondb` |
| **`APP_ROLE` / `APP_REGION`** | не заданы (`PRIMARY_ACTIVE`) | `APP_ROLE` не задан, `APP_REGION=ru-mirror` (`PRIMARY_ACTIVE`) |
| **`isFenced` / `writeAllowed`** | `false` / `true` | `false` / `true` |
| **Нумерация заказов** | `SELECT nextval('order_number_seq')` | `SELECT nextval('order_number_seq')` *(без префикса `RU-`, 0 коллизий)* |
| **Идемпотентность / Rate Limit** | Общие PG-таблицы `idempotency_keys` и `rate_limit_entries` | Те же общие PG-таблицы |
| **Telegram Webhooks & Cron** | Активны **только** на `www.alibros.ru` | Отключены на RU-узле (0 дублей) |
| **Исходящий Telegram** | Напрямую к `api.telegram.org` | Через `TELEGRAM_RELAY_URL` → Vercel (`0514c3e`) → `api.telegram.org` |
| **DR Standby Fencing** | — | При `APP_ROLE=standby` или `APP_REGION=ru` остаётся fail-closed (`isFenced=true`, `writeAllowed=false`) |

---

## 2. Автоматизированный сценарий переключения с auto-rollback

Скрипт: [`infra/firstvds-ru-web/switch-ru-edge-to-production.sh`](../infra/firstvds-ru-web/switch-ru-edge-to-production.sh)

### Этап A. Подготовка candidate env (локальный скрытый ввод, без чата и Git)
Сохраните боевые переменные из **Vercel Production Environment Variables** во временный файл `/tmp/prod-candidate.env` (`chmod 600`) на FirstVDS (не трогая `/etc/alibros-web/app.env`), обязательно сохранив текущие `TELEGRAM_RELAY_URL` и `TELEGRAM_RELAY_SECRET`.

### Этап B. Предварительная проверка (`--dry-run`, 0 изменений)
```bash
sudo /usr/local/bin/alibros-switch-ru-edge-to-production.sh --dry-run /tmp/prod-candidate.env
```
Проверяет синтаксис `KEY=VALUE`, наличие всех 19 обязательных переменных, точный Production host `ep-restless-wave-b9k0ye9q-pooler`, `sslmode=require`, `APP_REGION=ru-mirror`, отсутствие `APP_ROLE=standby`, длины секретов, `S3_BUCKET=alibros-logistics-files` и отсутствие `TELEGRAM_*_BOT_TOKEN` на VPS.

### Этап C. Атомарное переключение + 7 проверок + автоматический rollback (`--apply`)
```bash
sudo /usr/local/bin/alibros-switch-ru-edge-to-production.sh --apply /tmp/prod-candidate.env --i-have-owner-approval
shred -u /tmp/prod-candidate.env
```
Скрипт выполняет строго последовательно:
1. Повторно валидирует candidate env и проверяет неизменность `/etc/alibros-dr/backup.env`.
2. Создаёт проверяемую по SHA-256 резервную копию `/etc/alibros-web/app.env.staging.bak.<UTC_STAMP>` (и `/etc/alibros-web/app.env.staging.bak`).
3. Атомарно заменяет `/etc/alibros-web/app.env` (`install` → `mv -f`, права `0640 root:alibros`).
4. Перезапускает **только** `alibros-web.service` и ждёт готовности до 20с.
5. Прогоняет 7 критических гейтов (таблица ниже).
6. **При падении ЛЮБОГО гейта:** автоматически восстанавливает исходный Staging `app.env` из резервной копии, перезапускает `alibros-web.service` и проверяет, что сервер снова `active`, `healthy` и подключён к Staging (`ep-soft-silence-bgbl1fpn`).

---

## 3. Точные критерии PASS / FAIL

| # | Гейт | Критерий PASS | Критерий FAIL (триггер auto-rollback) |
|---|---|---|---|
| **1** | `systemd` | `alibros-web.service` = `active` и отвечает `127.0.0.1:3000/api/health` ≤ 20с | Не запустился / timeout > 20с |
| **2** | HTTPS Health & Fencing | `GET https://ru.alibros.ru/api/health` → `200`, `status=healthy`, `database=connected`, `region=ru-mirror`, `isFenced=false`, `writeAllowed=true`, `state=PRIMARY_ACTIVE` | Любой статус ≠ 200, `database != connected` или `isFenced=true` |
| **3** | Production DB Identity | Read-only SQL: `neondb`, `project_id=wild-sea-86447159`, `branch_id=br-snowy-violet-b93o61cs`, `tables >= 23`, `order_number_seq=true` | Несовпадение проекта/ветки/БД или ошибка подключения |
| **4** | JWT / Auth | `POST https://ru.alibros.ru/api/auth/login` на тестовый невалидный ввод → `HTTP 400/401` (0 ошибок 500) + `JWT_SECRET` (len ≥ 32, идентичен Vercel) | `HTTP 500` / ошибка конфигурации |
| **5** | Telegram Relay | Read-only `getMe` (`bot=manager`) через `TELEGRAM_RELAY_URL` → `HTTP 200`, `"ok":true` (0 сообщений отправлено) | Статус ≠ 200 или `"ok":false` |
| **6** | Production R2 | Read-only `aws s3api head-bucket --bucket alibros-logistics-files` → `exit 0` | Ошибка доступа / неверный ключ / неверный endpoint |
| **7** | DR-изоляция | `/usr/local/bin/alibros-verify-dr-vm-security.sh` → `PASS=13, FAIL=0` | Любой `FAIL > 0` |
| **8** | **Ручная проверка в РФ (после скрипта)** | Вход реальным аккаунтом с Android, Windows и iPhone **из РФ без VPN**, видны 15 складов, 9 заказов, фото R2, сессия держится после F5 | Не открывается / `ChunkLoadError` / ошибка авторизации → выполнить ручной откат (раздел 4) |

---

## 4. Ручной мгновенный откат (< 10 секунд)

Если после прохождения автоматических гейтов выявлена проблема при ручной проверке на устройствах в РФ:
```bash
ssh root@141.133.190.68 '
cp -p /etc/alibros-web/app.env.staging.bak /etc/alibros-web/app.env
chmod 0640 /etc/alibros-web/app.env && chown root:alibros /etc/alibros-web/app.env
systemctl restart alibros-web.service
sleep 3 && curl -sS --http2 https://ru.alibros.ru/api/health; echo ""
'
```
После отката убедиться, что `DATABASE_URL` снова указывает на `ep-soft-silence-bgbl1fpn` (Staging). Основной `https://www.alibros.ru` не затрагивается ни при переключении, ни при откате.

---

## 5. Список действий, требующих отдельного разрешения владельца
1. Передача актуальных Production Environment Variables из **Vercel Dashboard** (`DATABASE_URL`, `DIRECT_URL`, `JWT_SECRET`, `CRON_SECRET`, `S3_*`, `TELEGRAM_MANAGER_GROUP_*`) во временный файл `/tmp/prod-candidate.env` на FirstVDS.
2. Явное разрешение на запуск `switch-ru-edge-to-production.sh --apply ... --i-have-owner-approval`.
3. Ручная проверка входа и просмотра данных на `https://ru.alibros.ru` с реальных устройств в РФ без VPN (Android, Windows, iPhone).
4. *(Отдельный будущий этап)* Включение Production DR backups (`ALLOW_PRODUCTION_BACKUP=true`) — не входит в текущее переключение.
