# AliBros Logistics — Final Production Switch & Auto-Rollback Runbook (RU Edge `https://ru.alibros.ru`)

> **Сервер:** FirstVDS VPS `141.133.190.68` (Ubuntu 24.04.5, 1 vCPU, 2 GB RAM + 2 GB `/swapfile` + 900 MB `zram0`, 60 GB SSD)  
> **Подтверждённая Production DB:** Neon Project `alibros-staging` (`wild-sea-86447159`), Branch `br-snowy-violet-b93o61cs`, Database `neondb`, Endpoint `ep-restless-wave-b9k0ye9q-pooler.c-7.eu-central-1.aws.neon.tech` (PostgreSQL 18.7, 23 таблицы, 6 миграций, `order_number_seq` существует, `last_value=9`).  
> **Изоляция:** Vercel Production (`https://www.alibros.ru`), Neon схема/миграции, DNS `alibros.ru`/`www.alibros.ru` и DR-контур (`/etc/alibros-dr/backup.env`, `ALLOW_PRODUCTION_BACKUP=false`, `STANDBY_WRITE_ENABLED=false`, PostgreSQL 18.7) **не затрагиваются**.

---

## 1. Архитектура Active-Active и Fencing

| Параметр | Vercel Production (`www.alibros.ru`) | FirstVDS RU Edge (`ru.alibros.ru`) |
|---|---|---|
| **БД** | `ep-restless-wave-b9k0ye9q-pooler` / `neondb` | Та же самая `ep-restless-wave-b9k0ye9q-pooler` / `neondb` |
| **`APP_ROLE` / `APP_REGION`** | не заданы (`PRIMARY_ACTIVE`) | `APP_ROLE` не задан, `APP_REGION=ru-mirror` (`PRIMARY_ACTIVE`) |
| **`isFenced` / `writeAllowed`** | `false` / `true` | `false` / `true` |
| **Нумерация заказов** | `SELECT nextval('order_number_seq')` | `SELECT nextval('order_number_seq')` *(без префикса `RU-`, 0 коллизий)* |
| **Идемпотентность / Rate Limit** | Общие PG-таблицы `idempotency_keys` и `rate_limit_entries` | Те же общие PG-таблицы |
| **Telegram Webhooks & Cron** | Активны **только** на `www.alibros.ru` | Отключены на RU-узле (0 дублей; в коде нет `getUpdates` и серверных `setInterval`) |
| **Исходящий Telegram** | Напрямую к `api.telegram.org` | Через `TELEGRAM_RELAY_URL` → Vercel (`0514c3e`) → `api.telegram.org` |
| **DR Standby Fencing** | — | При `APP_ROLE=standby` или `APP_REGION=ru` остаётся fail-closed (`isFenced=true`, `writeAllowed=false`) |

---

## 2. Автоматизированный сценарий переключения с auto-rollback

Скрипт: [`infra/firstvds-ru-web/switch-ru-edge-to-production.sh`](../infra/firstvds-ru-web/switch-ru-edge-to-production.sh) *(без `source`/`eval`, без передачи секретов в `argv`, со строгим allowlist переменных и обработчиками `INT`/`TERM`/`HUP`/`EXIT`)*.

### Этап 0. Установка скрипта на FirstVDS (однократно)
```bash
scp infra/firstvds-ru-web/switch-ru-edge-to-production.sh root@141.133.190.68:/tmp/switch-ru-edge-to-production.sh
ssh root@141.133.190.68 'install -m 0755 -o root -g root /tmp/switch-ru-edge-to-production.sh /usr/local/bin/alibros-switch-ru-edge-to-production.sh && rm -f /tmp/switch-ru-edge-to-production.sh'
```

### Этап A. Подготовка защищённого candidate env (локальный скрытый ввод, без `/tmp`, чата и Git)
1. Перед переключением убедитесь в **Cloudflare Dashboard → R2 → `alibros-logistics-files` → API Tokens**, что боевой R2-токен имеет права **`Object Read & Write`** (т.к. автоматический Gate 6 выполняет только read-only `head-bucket`, не проверяя `PutObject`/`DeleteObject`).
2. Сохраните актуальные боевые переменные из **Vercel Dashboard → Production Environment Variables** в защищённый файл **`/etc/alibros-web/prod-candidate.env`** (`chmod 600`, владелец `root:root`, НЕ symlink, НЕ `/tmp/`), обязательно сохранив текущие `TELEGRAM_RELAY_URL` и `TELEGRAM_RELAY_SECRET`.
   - Разрешены строго 18 обязательных ключей + 2 опциональных (`CRON_SECRET` — не требуется на RU Edge, пока Google Sheets отложен; `TELEGRAM_MANAGER_GROUP_TOPIC_ID` — если используется топик). Любые неизвестные ключи, дубликаты и `TELEGRAM_*_BOT_TOKEN` жёстко блокируются.

### Этап B. Предварительная проверка (`--dry-run`, 0 изменений)
```bash
sudo /usr/local/bin/alibros-switch-ru-edge-to-production.sh --dry-run /etc/alibros-web/prod-candidate.env
```

### Этап C. Атомарное переключение + 7 проверок + автоматический rollback (`--apply`)
```bash
sudo /usr/local/bin/alibros-switch-ru-edge-to-production.sh --apply /etc/alibros-web/prod-candidate.env --i-have-owner-approval
shred -u /etc/alibros-web/prod-candidate.env
```
Скрипт выполняет строго последовательно:
1. Проверяет права (`0600`), владельца (`root`), отсутствие symlink, синтаксис, строгий allowlist, отсутствие дубликатов и неизменность `/etc/alibros-dr/backup.env`.
2. Создаёт проверяемую по SHA-256 резервную копию `/etc/alibros-web/app.env.staging.bak.<UTC_STAMP>` (и `/etc/alibros-web/app.env.staging.bak`).
3. Атомарно заменяет `/etc/alibros-web/app.env` (`cp` → `chmod 0640` → `chown root:alibros` → `mv -f`).
4. Перезапускает **только** `alibros-web.service` и ждёт готовности до 20с.
5. Прогоняет 7 критических гейтов (таблица ниже).
6. **При падении ЛЮБОГО гейта или получении `INT`/`TERM`/`HUP`:** автоматически откатывает `/etc/alibros-web/app.env` из резервной копии (с `set +e`), проверяет совпадение **SHA-256** восстановленного файла с исходным Staging, перезапускает `alibros-web.service` и проверяет возврат на Staging (`ep-soft-silence-bgbl1fpn`). Код выхода `20` — успешный rollback; код выхода `99` — критический сбой самого rollback (требует ручного вмешательства).

---

## 3. Точные критерии PASS / FAIL

| # | Гейт | Критерий PASS | Критерий FAIL (триггер auto-rollback) |
|---|---|---|---|
| **1** | `systemd` | `alibros-web.service` = `active` и отвечает `127.0.0.1:3000/api/health` ≤ 20с | Ошибка `systemctl restart` или timeout > 20с |
| **2** | HTTPS Health, Freshness & Fencing | `GET https://ru.alibros.ru/api/health` → `200`, `status=healthy`, `database=connected`, `region=ru-mirror`, `uptimeSeconds <= 60`, `isFenced=false`, `writeAllowed=true`, `state=PRIMARY_ACTIVE` | Статус ≠ 200, `uptimeSeconds > 60`, `database != connected` или `isFenced=true` |
| **3** | Production DB Identity | Read-only SQL: `neondb`, `project_id=wild-sea-86447159`, `branch_id=br-snowy-violet-b93o61cs`, `tables >= 23`, `order_number_seq=true` и явное наличие 10 ключевых таблиц (`users`, `orders`, `warehouses`, `client_profiles`, `driver_profiles`, `manager_profiles`, `order_photos`, `idempotency_keys`, `rate_limit_entries`, `_prisma_migrations`) | Несовпадение проекта/ветки/БД, отсутствие ключевых таблиц или ошибка подключения |
| **4** | Auth Pipeline | `POST https://ru.alibros.ru/api/auth/login` на невалидный ввод → `HTTP 400/401` (0 ошибок 500). *Примечание: фактическое совпадение `JWT_SECRET` с Vercel подтверждается копированием из Vercel Dashboard и входом реальным аккаунтом на Gate 8.* | `HTTP 500` / сбой авторизации |
| **5** | Telegram Relay | Read-only `getMe` (`bot=manager`) через Python `urllib` (0 секретов в `argv`, 0 сообщений) → `HTTP 200`, `"ok":true` | Статус ≠ 200 или `"ok":false` |
| **6** | Production R2 Reachability | Read-only `aws s3api head-bucket --bucket alibros-logistics-files` (env-only) → `exit 0`. **Ограничение:** `head-bucket` проверяет доступность бакета и `HeadBucket`/`ListBucket`, но **не доказывает** права `PutObject`/`GetObject`/`DeleteObject` — права **`Object Read & Write`** должны быть подтверждены в Cloudflare Dashboard до переключения. | Ошибка доступа / неверный ключ / неверный endpoint |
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
1. Подтверждение в Cloudflare Dashboard, что боевой R2-токен для `alibros-logistics-files` имеет права `Object Read & Write`.
2. Передача актуальных Production Environment Variables из **Vercel Dashboard** в `/etc/alibros-web/prod-candidate.env` (`chmod 600`, `root:root`) на FirstVDS.
3. Явное разрешение на установку и запуск `/usr/local/bin/alibros-switch-ru-edge-to-production.sh --apply /etc/alibros-web/prod-candidate.env --i-have-owner-approval`.
4. Ручная проверка входа и просмотра данных на `https://ru.alibros.ru` с реальных устройств в РФ без VPN (Android, Windows, iPhone).
5. *(Отдельный будущий этап)* Включение Production DR backups (`ALLOW_PRODUCTION_BACKUP=true`) — не входит в текущее переключение.
