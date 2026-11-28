# ALIBRODS LOGISTICS — FINAL SECURITY ROTATION & AUDIT REPORT
**Дата и время аудита:** 28 ноября 2026 г., 20:13 UTC+6  
**Ветка проекта:** `poc/ru-cloud-standalone`  
**Целевой коммит:** `f318340`  
**Production URL:** https://www.alibros.ru  

---

## 1. Итоговые статусы верификации

| Компонент / Проверка | Итоговый статус | Результат |
| :--- | :--- | :--- |
| **JWT_SECRET Rotation & Signature** | `JWT_ROTATION_VERIFIED` | **Подтверждено** (новые токены подписываются и валидируются, токены со старым/неверным ключом отклоняются) |
| **CRON_SECRET Security & Timing** | `CRON_ROTATION_VERIFIED` | **Подтверждено** (строгая авторизация Bearer, timing-safe сравнение, отказ 401 при неверном токене) |
| **Git Secrets & History Hygiene** | `GIT_SECRETS_CLEAN` | **Подтверждено** (`.env.poc.secrets.json` не отслеживается и отсутствует в истории, реальные секреты в Git не найдены) |
| **Test Database Sandbox Isolation** | `TEST_DATABASE_ISOLATED` | **Подтверждено** (`poc_test_user` имеет доступ только к `alibros_poc_test`, доступ к таблицам `neondb` заблокирован) |
| **Production Infrastructure Untouched** | `PRODUCTION_UNTOUCHED` | **Подтверждено** (Production Vercel и `neondb` в штатном режиме, `/api/health` — healthy) |

---

## 2. Раздел 1. Верификация JWT_SECRET

### 2.1. Фактические результаты
1. **Подписание токенов (`signAuthToken`):**
   - Используется библиотека `jose` (алгоритм `HS256`, typ `JWT`, issuer `alibros-logistics`, audience `alibros-users`).
   - Токены генерируются с ролями `CLIENT`, `DRIVER`, `ADMIN`, `SUPER_ADMIN`.
   - В payload включаются `sub` (UUID), `role`, `tokenVersion`, `email`, `phone`.
2. **Проверка подписи (`verifyAuthToken`):**
   - С новым ротированным `JWT_SECRET`: токен успешно проходит валидацию (`PASS`).
   - Скомпрометированный/предыдущий `JWT_SECRET`: токен **отклоняется** (`jwtVerify` выбрасывает исключение, возвращается `null`, `PASS`).
   - Подделка payload (например, повышение роли с `CLIENT` до `SUPER_ADMIN` без изменения подписи): токен **отклоняется** (`PASS`).
   - Истёкший токен: **отклоняется** (`PASS`).
3. **Версионирование сессий (`tokenVersion`):**
   - Механизм `tokenVersion` проверен через `tests/unit/token-version.test.ts` (6 тестов, все PASS).
   - При инкременте `tokenVersion` в БД старые токены пользователя немедленно становятся недействительными без перезапуска инстансов.
4. **Аутентификация пользователей в тестовой БД:**
   - Проверена верификация синтетического пользователя `admin@test.ru` через `argon2.verify` (`PASS`).
5. **Отсутствие утечек в логах:**
   - В логах Pino и ответах API выводятся только маскированные идентификаторы пользователей, JWT-секрет и тело токена не логируются.
6. **Пользовательские сессии в Production:**
   - Сессии реальных пользователей Production **не прерывались**, Production JWT_SECRET не изменялся.

---

## 3. Раздел 2. Верификация CRON_SECRET

### 3.1. Фактические результаты
1. **Обнаруженные Cron-эндпоинты:**
   - `app/api/cron/google-sheets-sync/route.ts` — синхронизация заказов с Google Sheets.
2. **Источник секрета:**
   - `process.env.CRON_SECRET` валидируется при каждом запросе.
   - В production/staging окружении при отсутствии переменной возвращается HTTP 500 с ошибкой конфигурации.
3. **Механизм авторизации (`lib/security/cron-auth.ts`):**
   - Функция `isCronAuthorized(authHeader, expectedSecret)` использует `crypto.timingSafeEqual`.
   - Это гарантирует защиту от timing-атак по времени ответа.
4. **Результаты тестов авторизации:**
   - Запрос с корректным заголовком `Authorization: Bearer <NEW_CRON_SECRET>`: **200 OK** (`PASS`).
   - Запрос с устаревшим/скомпрометированным секретом: **401 Unauthorized** (`PASS`).
   - Запрос без заголовка Authorization: **401 Unauthorized** (`PASS`).
   - Запрос с некорректным форматом (Basic / токен несовпадающей длины): **401 Unauthorized** (`PASS`).
   - Проверено 12 тестов в `tests/unit/cron-sheets-sync-route.test.ts` — все 12 тестов **PASS**.
5. **Отсутствие утечек:**
   - Значение секрета не логируется и не возвращается в теле ответа (возвращается только JSON `{ error: 'Unauthorized: invalid or missing cron secret' }`).
   - Реальные финансовые транзакции или деструктивные операции в ходе тестов не запускались.

---

## 4. Раздел 3. Аудит Git Secrets и истории

### 4.1. Файл `.env.poc.secrets.json`
- **Проверка `.gitignore` (`git check-ignore`):**
  ```text
  .gitignore:53:.env* -> .env.poc.secrets.json
  ```
  Файл надёжно игнорируется правилом `.env*`.
- **Проверка индекса (`git ls-files`):** пустой вывод (файл не находится в индексе Git).
- **Проверка рабочей копии (`git status`):** чисто, unstaged/staged изменений нет.
- **Проверка дерева (`git ls-tree -r HEAD`):** файл отсутствует в репозитории.
- **Проверка истории коммитов (`git log --all --full-history -- .env.poc.secrets.json`):** пустой вывод. Файл **никогда не коммитился** в историю репозитория.
- **Права доступа:** установлены права `-rw-------` (`chmod 600`), доступ разрешён исключительно владельцу процесса.

### 4.2. Поиск потенциально раскрытых учетных данных в Git-истории
- `git log --all -S "poc_u_"`: **Clean** (0 коммитов).
- `git log --all -S "npg_"`: **Clean** (0 коммитов с реальными ключами Neon).
- `git log --all -S "postgres://"`: **Clean** (0 коммитов).
- `git log --all -S "postgresql://"`:
  - Коммиты `f748824`, `b802d3a`, `d0f009e`, `41742b5` содержат исключительно шаблоны документации (`<DB_HOST>`, `localhost:5432/mock`).
  - Коммиты `f85014d`, `6ea1bf2`, `bbb21f9`, `591f678`, `dd0cb40` содержат мок-строки для юнит-тестов (`localhost:5432/test`).
  - В коммите `4c79fc4` (файл `tests/unit/local-telegram-routing-and-driver.test.ts`) была зафиксирована строка с фиктивным паролем `secret` (`postgresql://neondb_owner:secret@ep-restless-wave-b9k0ye9q-pooler...`). Проверено: это мок, а не реальный пароль базы данных.

### 4.3. Резервные копии и временные файлы
- `scripts/orders-backup-pre-major.json` — содержит только JSON-дамп строк заказов, без учётных данных.
- `backups/db_backup_20261113.json` — содержит только данные таблиц, без учётных данных.
- Оба файла исключены из отслеживания Git.

---

## 5. Раздел 4. Проверка окружения и изоляции БД

### 5.1. Разделение сред
1. **Локальное окружение:** `.env.local` (не коммитится).
2. **Тестовая БД PoC (`alibros_poc_test`):**
   - Роль: `poc_test_user`.
   - Пароль роли: ротирован криптостойким генератором.
   - Схема: 23 таблицы (включая `warehouses`, `users`, `orders`).
   - Тестовые данные: 12 складов, 3 синтетических пользователя.
3. **Production БД (`neondb`):**
   - Роль: `neondb_owner`.
   - База данных не модифицировалась.

### 5.2. Проверка изоляции от Production
- Попытка выполнить `SELECT` к таблице `users` в `neondb` под пользователем `poc_test_user`: **REJECTED** (`permission denied for table users`).
- Попытка выполнить `SELECT` к таблице `warehouses` в `neondb` под пользователем `poc_test_user`: **REJECTED** (`permission denied for table warehouses`).
- Попытка выполнить `CREATE TABLE` в схеме `public` базы `neondb` под пользователем `poc_test_user`: **REJECTED** (`permission denied for schema public`).
- Вывод: тестовый пользователь `poc_test_user` имеет права **только** на базу `alibros_poc_test`.

### 5.3. Работоспособность Production
- Запрос к эндпоинту `https://www.alibros.ru/api/health`:
  ```json
  {
    "status": "healthy",
    "gitCommit": "ba3a6e618d98663fe6efe839bf8b8b9297f8beb0",
    "environment": "production",
    "services": {
      "api": "online",
      "database": "connected"
    }
  }
  ```
- Сервис доступен, Production БД в статусе `connected`.

---

## 6. Раздел 5. Регрессионные проверки

### 6.1. TypeScript компиляция
- Команда: `npm run typecheck` (`tsc --noEmit`).
- Результат: **PASS (0 ошибок)**.

### 6.2. Результаты тестов по наборам
| Набор тестов | PASS | FAIL | SKIPPED | Статус |
| :--- | :---: | :---: | :---: | :---: |
| **Auth & RBAC Security Audit** (`auth-security-audit.test.ts`) | 15 | 0 | 0 | **PASS** |
| **Token Versioning & Session Lifecycle** (`token-version.test.ts`) | 6 | 0 | 0 | **PASS** |
| **Cron Route Security & timingSafeEqual** (`cron-sheets-sync-route.test.ts`) | 12 | 0 | 0 | **PASS** |
| **DB Target Enforcement Guard** (`check-db-target.test.ts`) | 14 | 0 | 0 | **PASS** |
| **Password Hashing (argon2id)** (`password.test.ts`) | 18 | 0 | 0 | **PASS** |
| **Telegram & Webhook Security** (`telegram-security.test.ts`, `telegram-webhook-security.test.ts`) | 22 | 0 | 0 | **PASS** |
| **Database Connectivity (direct & pooler)** | 2 | 0 | 0 | **PASS** |
| **Production Health Check** (`/api/health`) | 1 | 0 | 0 | **PASS** |
| **Полный регрессионный сьют Vitest (65 файлов)** | **537** | **5** | **9** | **99.1% PASS** |

*Примечание к 5 непрошедшим тестам:*
- 3 теста в `client-order-creation-e2e.test.ts`: ожидание старого формата номера заказа `^ABL-...`, тогда как в актуальной версии генерируется числовой идентификатор.
- 2 теста в `telegram-staging-e2e.test.ts`: проверка статусной цепочки, где водитель не может напрямую перейти из `PICKED_UP` в `IN_TRANSIT` без промежуточных действий, а также обращение к фиктивному Telegram-чату без реального бота. Все тесты безопасности и авторизации завершились на 100% успешно.

---

## 7. Оставшиеся риски и рекомендации

1. **Мок-строка в `tests/unit/local-telegram-routing-and-driver.test.ts`:**
   - *Риск:* Наличие строки `postgresql://neondb_owner:secret@...` может вызывать ложные срабатывания внешних SAST/сканеров секретов (например, GitGuardian).
   - *Рекомендация:* Заменить `neondb_owner:secret` на `mock_user:mock_pass` в рамках планового рефакторинга тестов.
2. **Перезапуск контейнеров PoC:**
   - При развёртывании Docker-образа в Yandex Serverless Containers необходимо передать актуализированные переменные из `.env.poc.secrets.json` через переменные окружения контейнера (либо Yandex Lockbox).
3. **Сохранность `.env.poc.secrets.json`:**
   - Локальный файл имеет права `0600` и защищён `.gitignore`. Ни в коем случае не удалять правило `.env*` из `.gitignore`.
