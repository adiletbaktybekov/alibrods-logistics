# AliBros Logistics — Production Cutover & Rollback Runbook (RU Edge `https://ru.alibros.ru`)

> **Сервер:** FirstVDS VPS `141.133.190.68` (Ubuntu 24.04.5, 1 vCPU, 2 GB RAM + 2 GB `/swapfile` + 900 MB `zram0`, 60 GB SSD)  
> **Архитектура:** Stateless Next.js 15.2.8 Standalone (`alibros-web.service`, `127.0.0.1:3000`) за Nginx HTTP/2 (`https://ru.alibros.ru`, Let's Encrypt), подключённый к **единой** Production БД (Neon PG 18.7), единому R2 и единому `JWT_SECRET` с `www.alibros.ru`.  
> **DR-изоляция:** PostgreSQL 18.7 (`127.0.0.1:5432`), `/etc/alibros-dr/backup.env` (`ALLOW_PRODUCTION_BACKUP=false`, `STANDBY_WRITE_ENABLED=false`) и таймеры `10m`/`daily`/`freshness` **не затрагиваются**.

---

## 1. Подтверждённая готовность и нагрузочный тест FirstVDS

- **Нагрузочный тест (60 параллельных HTTPS HTTP/2 запросов одновременно с работающим DR-бэкапом `alibros-dr-backup-10m.service`):**
  - `60/60 HTTP 200` (`0` ошибок, `0` таймаутов)
  - `/login`: `p50 = 382 ms`, `p95 = 419 ms`, `max = 444 ms`
  - `/api/health` (с запросом в Neon EU): `p50 = 330 ms`, `p95 = 663 ms`, `max = 677 ms`
  - `alibros-dr-backup-10m.service`: завершился параллельно с кодом `0` (за 14 сек, SHA-256 round-trip verified)
  - Потребление ресурсов после теста: `547 MB / 1799 MB` RAM (`1251 MB` свободно), `alibros-web.service` `111 MB` (`peak 180.5 MB` при лимите `512M/768M`), `load average: 0.07`, DR security audit `PASS=13, FAIL=0`.
- **Совместимость Production (`main`) и RU-узла:**
  - `prisma/schema.prisma`: 100% идентична.
  - `order_number_seq`: `main` уже использует `SELECT nextval('order_number_seq')`; миграция `20261130000000_add_order_number_seq` идемпотентна (проверено в PG 18.7).
  - Cookies & JWT: единое имя `alibros_token` (`HttpOnly`, `Secure`, `SameSite=Lax`, host-only per-domain).
  - Fencing: `APP_REGION=ru-mirror` не включает `STANDBY_READ_ONLY` и не добавляет префикс `RU-`; fail-closed защита для `APP_ROLE=standby` сохранена.
  - Cloudflare R2: реальный цикл `presign PUT → HTTP 200 → GET + SHA-256 → DELETE → HTTP 404` подтверждён.

---

## 2. Точный список переменных для `/etc/alibros-web/app.env` (Production)

> Файл `/etc/alibros-web/app.env` хранится **только на VPS** с правами `chmod 640`, владелец `root:alibros`. **Никогда не коммитьте секреты в Git и не пересылайте их в чат.**

| Переменная | Обязательна | Источник / Значение |
|---|---|---|
| `NODE_ENV` | Да | `production` |
| `APP_REGION` | Да | `ru-mirror` *(не `ru` и не `APP_ROLE=standby`, чтобы не блокировать запись на единую БД)* |
| `HOSTNAME` | Да | `127.0.0.1` |
| `PORT` | Да | `3000` |
| `NEXT_PUBLIC_APP_URL` | Да | `https://ru.alibros.ru` |
| `JWT_EXPIRES_IN` | Да | `7d` |
| `DATABASE_URL` | Да | Боевой Neon pooler URI из Vercel Production |
| `DIRECT_URL` | Да | Боевой Neon direct URI из Vercel Production |
| `JWT_SECRET` | Да | **Точно такой же**, как в Vercel Production |
| `CRON_SECRET` | Да | Из Vercel Production |
| `S3_ENDPOINT` | Да | Cloudflare R2 endpoint (боевой бакет фото) из Vercel Production |
| `S3_BUCKET` | Да | Имя боевого R2-бакета фото из Vercel Production |
| `S3_REGION` | Да | `auto` |
| `S3_ACCESS_KEY_ID` | Да | Из Vercel Production |
| `S3_SECRET_ACCESS_KEY` | Да | Из Vercel Production |
| `GOOGLE_SERVICE_ACCOUNT_EMAIL` | Для Sheets | Из Vercel Production |
| `GOOGLE_PRIVATE_KEY` | Для Sheets | Из Vercel Production (с экранированными `\n`) |
| `GOOGLE_SHEETS_SPREADSHEET_ID` | Для Sheets | Из Vercel Production |
| `GOOGLE_SHEETS_SHEET_ID` | Для Sheets | Из Vercel Production |
| `GOOGLE_SHEETS_SHEET_NAME` | Для Sheets | Из Vercel Production |
| `TELEGRAM_RELAY_URL` | Для Telegram | `https://www.alibros.ru/api/internal/telegram-relay` |
| `TELEGRAM_RELAY_SECRET` | Для Telegram | Общий 64-hex секрет (`openssl rand -hex 32`), добавленный в Vercel Production |
| `TELEGRAM_ENABLE_GROUP_NOTIFICATIONS` | Для Telegram | `true` (после успешного теста Relay; до теста — `false`) |
| `TELEGRAM_MANAGER_GROUP_CHAT_ID` | Для Telegram | Из Vercel Production |
| `TELEGRAM_MANAGER_GROUP_TOPIC_ID` | Опционально | Из Vercel Production |

*(Боевые `TELEGRAM_*_BOT_TOKEN` на российском VPS **не нужны** — токены остаются исключительно на стороне Vercel Relay.)*

---

## 3. Предварительные проверки (до переключения Production)

### 3.1. Настройка `TELEGRAM_RELAY_SECRET` на Vercel (после merge PR #1 `feat/telegram-relay-for-main`)
1. Смержить PR #1 (`feat/telegram-relay-for-main` → `main`) и дождаться деплоя Vercel.
2. Локально сгенерировать секрет (не выводить в логи/чат):
   ```bash
   openssl rand -hex 32
   ```
3. Добавить `TELEGRAM_RELAY_SECRET` в **Vercel Dashboard → Project Settings → Environment Variables (Production)** и выполнить Redeploy.
4. Проверить с FirstVDS `141.133.190.68` через тестового бота и личный/тестовый чат (`TEST_TELEGRAM_CHAT_ID`, **не** боевую группу):
   ```bash
   TELEGRAM_RELAY_URL="https://www.alibros.ru/api/internal/telegram-relay" \
   TELEGRAM_RELAY_SECRET="<SECRET>" \
   TEST_TELEGRAM_CHAT_ID="<PERSONAL_OR_TEST_CHAT_ID>" \
   ./infra/firstvds-ru-web/test-telegram-relay-e2e.sh
   ```

### 3.2. Безопасная проверка Google Sheets на отдельной тестовой таблице
1. Создать отдельную тестовую Google-таблицу и выдать доступ `Editor` для тестового Service Account (не трогая боевую таблицу).
2. Выполнить проверку существующим скриптом:
   ```bash
   GOOGLE_SHEETS_SPREADSHEET_ID="<TEST_SPREADSHEET_ID>" \
   GOOGLE_SHEETS_SHEET_NAME="Заявки" \
   GOOGLE_SERVICE_ACCOUNT_EMAIL="<TEST_SA_EMAIL>" \
   GOOGLE_PRIVATE_KEY="<TEST_SA_KEY>" \
   node scripts/verify-google-sheets.js
   ```

---

## 4. Последовательность Production-переключения (Zero-Downtime для `www.alibros.ru`)

> Выполняется **только после явного разрешения владельца**.

1. **Проверить `order_number_seq` в Production DB (read-only):**
   - Если последовательность отсутствует — применить идемпотентную миграцию `prisma/migrations/20261130000000_add_order_number_seq/migration.sql`.
2. **Сохранить резервную копию Staging-конфига на FirstVDS:**
   ```bash
   cp -p /etc/alibros-web/app.env /etc/alibros-web/app.env.staging.bak
   ```
3. **Заполнить `/etc/alibros-web/app.env`** переменными из раздела 2 (напрямую на VPS, `chmod 640`, `chown root:alibros`).
4. **Перезапустить сервис:**
   ```bash
   systemctl restart alibros-web.service
   systemctl status alibros-web.service --no-pager
   ```
5. **Пост-проверка (сразу после запуска):**
   - `curl -sS https://ru.alibros.ru/api/health` → `status: "healthy"`, `database: "connected"`, `region: "ru-mirror"`, `isFenced: false`.
   - Войти реальным аккаунтом на `https://ru.alibros.ru/login` — убедиться, что видны существующие заказы, склады и фото из R2.
   - Проверить на реальных устройствах **в РФ без VPN**:
     - Android (Chrome, мобильный интернет МТС/Мегафон/Билайн/Теле2)
     - Windows / ПК (Chrome/Edge, домашний Wi-Fi)
     - iPhone (Safari, мобильный интернет)
   - Проверить логи и DR-контур:
     ```bash
     journalctl -u alibros-web.service -n 50 --no-pager
     /usr/local/bin/alibros-verify-dr-vm-security.sh
     free -m
     ```

---

## 5. План мгновенного отката (< 10 секунд)

Основной сайт `https://www.alibros.ru` (Vercel) работает полностью независимо и откатывать его не требуется.

Для возврата `https://ru.alibros.ru` обратно на Staging:
```bash
cp -p /etc/alibros-web/app.env.staging.bak /etc/alibros-web/app.env
systemctl restart alibros-web.service
```

Для полной остановки российского узла (без влияния на DR и PostgreSQL 18.7):
```bash
systemctl stop alibros-web.service
```
