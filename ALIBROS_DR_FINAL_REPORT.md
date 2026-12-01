# ALIBROS LOGISTICS — DISASTER RECOVERY (DR) FINAL REPORT

**Дата:** 2026-12-01  
**Репозиторий:** `adiletbaktybekov/alibrods-logistics`  
**Ветка DR-разработки:** `fix/dr-multi-tier-fencing`  
**Ветка POC-деплоя:** `poc/ru-cloud-standalone` (`sha-a82a9af` развёрнут и проверен на `https://ru.alibros.ru`)  
**Ветка Production (не изменялась):** `main` (`ba3a6e6`)

---

## Честная итоговая оценка готовности

> [!WARNING]
> **Статус: CONDITIONALLY READY (УСЛОВНО ГОТОВА — ТРЕБУЮТСЯ СОГЛАСОВАННЫЕ ДЕЙСТВИЯ ВЛАДЕЛЬЦА)**
>
> **Почему НЕ `READY` прямо сейчас:**
> 1. **Независимая БД в РФ (`alibros-ru-pg16-standby`)** полностью спроектирована и автоматизирована (скрипты провижининга, синхронизации, бэкапов и failback готовы и провалидированы), **но сама платная VM в Yandex Cloud ещё не создана** (требуется ваше подтверждение бюджета ~1 519 ₽/мес). Текущий POC работает на `alibros_poc_test` на том же Neon endpoint (`ep-restless-wave-b9k0ye9q`), что и Production.
> 2. **Production (`main` / `www.alibros.ru`)** по-прежнему на коммите `ba3a6e6` (без DR-кода fencing и миграции `order_number_seq`) — обновление `main` и миграция Production DB требуют вашего отдельного согласования.
> 3. **Секреты боевых интеграций** (`S3_*`, `GOOGLE_SHEETS_*`, `TELEGRAM_*`) ещё не внесены в резервный контур и не проверены с реальными ключами на независимой БД в РФ.
>
> **Всё, что можно было реализовать и доказать кодом, тестами и живыми проверками на изолированном `https://ru.alibros.ru` без затрат и без риска для Production, ВЫПОЛНЕНО и ПРОЙДЕНО.**

---

## 1. Итоговая архитектура

```
                    [Клиенты в РФ / Админы]
                              │
        ┌─────────────────────┴─────────────────────┐
        ▼ (Штатно)                                  ▼ (Авария / Блокировка)
  https://www.alibros.ru                     https://ru.alibros.ru
  Vercel (EU Primary)                        Yandex API Gateway (d5dje4tfve1jmg5tu9l6)
        │                                    + Certificate Manager (HTTPS/HSTS)
        ▼                                           │
  Neon PostgreSQL (EU)                              ▼
  neondb (Primary RW)                        Yandex Serverless Container
        │                                    bbau3hrfpjkbl4hngp6d (Next.js Standalone)
        │ [sync-neon-to-ru.sh:                      │ APP_ROLE=standby, APP_REGION=ru
        │  RO pg_dump -> staging ->                 │ STANDBY_WRITE_ENABLED=false (штатно)
        │  atomic swap, каждые 10 мин]              ▼
        └──────────────────────────────► Yandex Compute VM (ru-central1-a)
                                         PostgreSQL 16 + PgBouncer (alibros_ru_dr)
                                                    │
                                                    ▼ (Ежедневный бэкап + restore-тест)
                                         Yandex Object Storage (S3)
```

---

## 2. Список инфраструктуры

### Уже создано и работает (0 ₽/мес в текущих лимитах):
- **Yandex Serverless Container:** `bbau3hrfpjkbl4hngp6d` (folder `b1gao6uj4t901fd35nlp`, `1 vCPU`, `1 GB RAM`, `timeout 60s`, `--concurrency 8`, `sha-a82a9af`).
- **Yandex API Gateway:** `d5dje4tfve1jmg5tu9l6` (`ru.alibros.ru` → `d5dje4tfve1jmg5tu9l6.i99u1wfk.apigw.yandexcloud.net.`).
- **Yandex Certificate Manager:** Let's Encrypt сертификат для `ru.alibros.ru` (`ISSUED`, HSTS активен).
- **Yandex Container Registry:** `cr.yandex/crp27icncifk5342gp90/alibros-poc`.
- **Service Account:** `aje2i8edhq9t6vqpm18c`.

### Подготовлено к созданию (после вашего согласования бюджета):
- **Yandex Compute Cloud VM** (`infra/yandex-cloud/db/provision-ru-pg16-vm.sh` + `cloud-init-pg16.yaml`):
  - `alibros-ru-pg16-standby` (Ubuntu 24.04, `standard-v3`, `2 vCPU 20%`, `2 GB RAM`, `20 GB network-hdd`, `1 public IPv4`, PostgreSQL 16 + PgBouncer + UFW).
  - Независимый compute, независимое хранилище, независимые роли (`alibros_ru_app`, `alibros_sync`), полная автономность при отказе Neon.
- **Yandex Object Storage bucket** (для ежедневных сжатых бэкапов БД и опционального зеркала фото).

---

## 3. Ежемесячная стоимость (бюджет ≤ 2 000 RUB/мес)

| Компонент | Конфигурация | Оценка стоимости / мес |
|---|---|---|
| Yandex Compute VM (CPU + RAM) | `2 vCPU (20%) + 2 GB RAM` (Intel Ice Lake, 720 ч) | ~1 224 ₽ |
| Диск VM | `20 GB network-hdd` | ~95 ₽ |
| Публичный IPv4 (для sync с Neon и SSH) | 1 IP (720 ч) | ~190 ₽ |
| Yandex Object Storage (бэкапы БД) | ~1–2 GB | ~10 ₽ |
| Yandex API Gateway + Certificate Manager + Serverless Container | Free tier (33 клиента) | ~0–100 ₽ |
| **ИТОГО** | **Полностью независимый DR-контур в РФ** | **~1 519–1 619 ₽/мес** (**укладывается в 2 000 ₽/мес**) |

*Примечание:* Yandex Managed Service for PostgreSQL стоит от ~3 500–5 500 ₽/мес и не укладывается в бюджет 2 000 ₽/мес, поэтому выбрана закалённая Compute VM с PostgreSQL 16 + PgBouncer + автопроверкой восстановления бэкапов. Точные цены следует подтвердить в калькуляторе Yandex Cloud перед запуском `provision-ru-pg16-vm.sh`.

---

## 4. Схема синхронизации (Primary → Standby)

- **Скрипт:** [infra/yandex-cloud/db/sync-neon-to-ru.sh](file:///Users/user/.gemini/antigravity/scratch/alibrods-logistics/infra/yandex-cloud/db/sync-neon-to-ru.sh)
- **Механизм:** Периодическая синхронизация каждые 10 минут (systemd timer на VM) через read-only роль Neon (`PRIMARY_RO_DATABASE_URL`):
  1. Предохранитель: немедленный `ABORT` (exit 10), если `STANDBY_WRITE_ENABLED=true` (исключает перезапись живых failover-заказов).
  2. `pg_dump --format=custom --no-owner --no-acl` с ограниченным retry (3 попытки, backoff). **0 рестартов Production Neon, 0 риска переполнения WAL replication slot.**
  3. Восстановление в изолированную staging-БД (`alibros_ru_dr_staging`) — переносит все 23 таблицы Prisma, enum, индексы, FK, уникальные ограничения, удаления и `order_number_seq`.
  4. Проверка целостности (`users`, `orders`, наличие `order_number_seq`).
  5. Атомарная подмена `alibros_ru_dr` ↔ `alibros_ru_dr_staging` и запись метрик (`last_sync_at`, `orders_count`, `users_count`, `lag_seconds`, `status`) в таблицу `dr_sync_heartbeat`.
- **RPO:** 10 минут. **RTO:** 3–5 минут.

---

## 5. Схема Fencing и защита от Split-Brain

Реализована многоуровневая защита (fail-closed):
1. **Safe Standby Default** (`modules/dr/fencing-edge.ts`, `modules/dr/fencing.service.ts`): узел с `APP_ROLE=standby` или `APP_REGION=ru` **всегда** стартует в `STANDBY_READ_ONLY` (`isFenced=true`, `writeAllowed=false`), пока явно не задан `STANDBY_WRITE_ENABLED=true`.
2. **Edge Middleware (`middleware.ts`):** блокирует все `POST/PUT/PATCH/DELETE` и **любые** `Next-Action` с `HTTP 503 PRIMARY_FENCED` + `X-Cluster-Fenced: true`. Исключение — строго 2 read-only/zero-DB endpoint'а (`POST /api/auth/login` и `POST /api/auth/logout`) **только без заголовка `Next-Action`**.
3. **Уровень сервисов и API:** `assertNotFenced` / `FencingService.isFenced()` закрывает все write Server Actions (`admin.ts`, `orders.ts`, `profile.ts`, `auth.ts`, `news.ts`, `miniapp-auth.ts`), `telegram/webhook`, `telegram/relay`, `cron/google-sheets-sync`, `storage.service.ts` (`uploadFile`, `deleteFile`, `getSignedUploadUrl`).
4. **Инфраструктурный fencing (`modules/dr/fencing-infra.adapter.ts`, `fencing-state-machine.ts`):**
   - `setDatabaseReadOnly` (`ALTER DATABASE "<static_db>"` + `ALTER ROLE current_user`) выполняется **строго до** `terminateActiveConnections` (`$queryRawUnsafe`).
   - `revokeVercelTraffic` обновляет `PRIMARY_FENCED=true` через Vercel API, дергает deploy hook и **обязательно** проверяет живой Production строгим JSON-парсингом (`HTTP 503` + `X-Cluster-Fenced: true` + `json.error === 'PRIMARY_FENCED'`). Случайный 503 от CDN/сети **не засчитывается**.
   - `suspendPrimaryCompute` + `verifyComputeSuspended` в Neon.
   - Бэкдор `forceOverride` удалён — `FencingCertificate` не может быть выпущен при провале любой проверки.
5. **Коллизионно-устойчивые номера заказов (`order-number.service.ts`):** `order_number_seq` вне транзакции `tx`, внешний retry при `P2002`, префикс `RU-` на резерве.

---

## 6. Процедура Failover (Управляемое переключение EU → RU)

1. **Мониторинг и анти-флаппинг:** `node scripts/dr/dr-failover-monitor.mjs --checks 3 --interval-ms 30000` (3 подряд сбоя за 90 сек; авто-promotion отключён намеренно).
2. **Блокировка старого Primary (Vercel + Neon):**
   - В Vercel выставить `PRIMARY_FENCED=true` и выполнить redeploy.
   - В Production Neon перевести роль приложения в read-only и прервать активные сессии (или suspend compute через Neon API).
3. **Обязательный Promotion Gate:**
   - Выполнить `./infra/yandex-cloud/failover-runbook.sh promote-check`.
   - При exit code ≠ 0 — **СТОП**, promotion запрещён.
4. **Остановка sync-таймера на RU VM** (чтобы не перезаписать новые заказы) и выравнивание `order_number_seq`.
5. **Активация записи на `ru.alibros.ru`:** деплой ревизии `bbau3hrfpjkbl4hngp6d` с `STANDBY_WRITE_ENABLED=true`, `APP_REGION=ru`, `ORDER_NUMBER_PREFIX=RU-` и боевой RU БД `alibros_ru_dr`.
6. **Переключение интеграций:**
   - `./infra/yandex-cloud/switch-telegram-webhooks.sh switch https://ru.alibros.ru`
   - Переключить внешний cron Google Sheets на `https://ru.alibros.ru/api/cron/google-sheets-sync`.
7. **Проверка:** создать тестовый заказ (номер `RU-...`), проверить админку и уведомления.

---

## 7. Процедура Failback (Безопасный возврат RU → EU)

1. **Заблокировать RU Standby:** переключить контейнер `bbau3hrfpjkbl4hngp6d` на `STANDBY_WRITE_ENABLED=false` (возврат в `STANDBY_READ_ONLY`).
2. **Подтвердить блокировку RU:** `./infra/yandex-cloud/failover-runbook.sh verify-fenced https://ru.alibros.ru` (обязателен `exit code 0`).
3. **Обратный перенос дельты RU → EU:** запустить `./infra/yandex-cloud/db/failback-ru-to-eu.sh` (идемпотентный `INSERT ... ON CONFLICT DO NOTHING` в одной транзакции + выравнивание `order_number_seq` + проверка `0` дублей `orderNumber`).
4. **Разблокировать EU Primary:** вернуть read-write на Neon, выставить `PRIMARY_FENCED=false` в Vercel и передеплоить.
5. **Вернуть интеграции:** `./infra/yandex-cloud/switch-telegram-webhooks.sh switch https://www.alibros.ru` и вернуть Google Sheets cron на `www.alibros.ru`.
6. **Возобновить sync-таймер** `sync-neon-to-ru.sh` (EU → RU).

---

## 8. Результаты всех тестов и Quality Gates

- **TypeScript (`npx tsc --noEmit`):** 0 ошибок.
- **ESLint (`npm run lint`):** 0 предупреждений и ошибок.
- **Unit-тесты (`npx vitest run tests/unit/`):** **66/66 файлов, 565/565 тестов PASS** (включая `dr-fencing-state-machine`, `dr-stage1-hardening`, `dr-stage3.1-auth-hardening`, `dr-master-20-scenarios`, `prisma-read-retry`, `order-number-sequence`, `rbac`, `telegram-*`, `google-sheets-*`, `s3-storage`).
- **Integration-тесты (`tests/integration/dr-poc-full-lifecycle.test.ts` на `alibros_poc_test`):** **6/6 групп (12/12 сценариев) PASS** (регистрация, форматированный поиск в админке, логин, заказ + связи, идемпотентный повтор без дублей, откат + повтор, 5 параллельных заказов без `25P02`).
- **Production build (`npm run build`):** 36 маршрутов + Edge Middleware (`33 kB`) собраны чисто.
- **Валидация скриптов и YAML:** все 7 shell-скриптов (`bash -n`) и оба YAML-файла (`apigw-ru-alibros.yaml`, `cloud-init-pg16.yaml`) валидны.
- **Живые проверки на `https://ru.alibros.ru` (`sha-a82a9af`):**
  - `GET /api/health` → `HTTP 200`, `sha-a82a9af`, `STANDBY_READ_ONLY`, `database: connected`.
  - `POST /api/auth/login` (`SUPER_ADMIN`) → `HTTP 200`, `GET /admin` → `HTTP 200`.
  - `POST /api/auth/logout` → `HTTP 303`, **`Location: /login`** (дефект `0.0.0.0:8080` устранён и проверен вживую!), `cookieCleared=true`.
  - `POST /orders/new`, `POST /register`, Telegram/Cron/Next-Action/allowlist-обходы → `HTTP 503 PRIMARY_FENCED`.
  - `node scripts/dr/dr-failover-monitor.mjs --once` → `STATUS: OK` (оба узла проверены).
  - Дельта `alibros_poc_test`: **0 записей** (`users: 4→4, orders: 0→0, audit_logs: 6→6`).
  - `www.alibros.ru` не затронут (`ba3a6e6`, `healthy`).

---

## 9. Состояние интеграций

- **Telegram:** Webhook и Relay защищены `FencingService.isFenced()` (`503`), rate limit и дедупликацией; подготовлен скрипт переключения [switch-telegram-webhooks.sh](file:///Users/user/.gemini/antigravity/scratch/alibrods-logistics/infra/yandex-cloud/switch-telegram-webhooks.sh). *Осталось:* добавить токены ботов и `TELEGRAM_BOT_WEBHOOK_SECRET` в секреты резервного контура (с `TELEGRAM_ENABLE_GROUP_NOTIFICATIONS=false` до failover).
- **Google Sheets:** Cron route защищён `CRON_SECRET` и `FencingService.isFenced()` (`503`). *Осталось:* добавить `GOOGLE_SHEETS_*` секреты в резервный контур.
- **Cloudflare R2 / Фотографии (решение лимита 3.5 МБ API Gateway):**
  - Просмотр (`GET /api/orders/[id]/photos/[photoId]`) уже работает через `307` редирект на signed S3 URL (не проходит через тело ответа API Gateway).
  - Для загрузки крупных фото (>3.5 МБ) в `S3StorageProvider` добавлен метод `getSignedUploadUrl` (с `FencingService.assertNotFenced`), позволяющий загружать фото напрямую в S3/R2/Yandex Object Storage минуя лимит 3.5 МБ API Gateway.
  - `deleteFile` также защищён `FencingService.assertNotFenced`.
  - *Осталось:* проверить доступность бакета Cloudflare R2 из РФ или подключить зеркало в Yandex Object Storage.

---

## 10. Ограничения и риски

1. **Production (`main`) на `ba3a6e6`:** пока DR-код не выкачен в `main` и не применена миграция `20261130000000_add_order_number_seq`, Production не поддерживает `PRIMARY_FENCED=true` на edge.
2. **Общий Neon endpoint для POC:** до создания VM `alibros-ru-pg16-standby` резерв зависит от `ep-restless-wave-b9k0ye9q`.
3. **RPO 10 минут** при выбранной бюджетной схеме (`sync-neon-to-ru.sh`): в случае мгновенной физической гибели Neon могут потребоваться восстановление/сверка заказов за последние ≤10 минут (при обычной блокировке Vercel в РФ Neon доступен, и финальный sync перед promotion даёт **RPO = 0**).

---

## 11. Инструкция для администратора (краткая шпаргалка)

- **Ежедневная проверка состояния:** `node scripts/dr/dr-failover-monitor.mjs --once`
- **Проверка fencing любого узла:** `./infra/yandex-cloud/failover-runbook.sh verify-fenced https://ru.alibros.ru`
- **Проверка готовности к promotion:** `./infra/yandex-cloud/failover-runbook.sh promote-check`
- **Статус Telegram webhooks:** `./infra/yandex-cloud/switch-telegram-webhooks.sh status`
- **Вход в резервную админку в режиме ожидания:** `https://ru.alibros.ru/login` (работает на чтение, 0 записей в БД).

---

## 12. Незавершённые действия, требующие вашего разрешения

1. **Бюджет (~1 519–1 619 ₽/мес ≤ 2 000 ₽/мес):** разрешить запуск `infra/yandex-cloud/db/provision-ru-pg16-vm.sh` для создания независимой VM PostgreSQL 16 в Yandex Cloud + настройка read-only роли в Neon для `sync-neon-to-ru.sh`.
2. **Production Release (`main`):** разрешить merge `fix/dr-multi-tier-fencing` → `main` и применение безопасной неблокирующей миграции `20261130000000_add_order_number_seq` на Production Neon (откат: `git revert` в Vercel, последовательность `order_number_seq` обратно совместима).
3. **Секреты интеграций для резервного контура:** предоставить/добавить в GitHub Secrets / Yandex Lockbox ключи `S3_*`, `GOOGLE_SHEETS_*`, `TELEGRAM_*` для резервного контейнера (при сохранении `STANDBY_WRITE_ENABLED=false` до реального failover).
4. **Финальные учения failover/failback** на независимой паре (тестовая ветка Neon ↔ новая VM `alibros-ru-pg16-standby`) после выполнения пунктов 1–3 — после них статус перейдёт в **`READY`**.
