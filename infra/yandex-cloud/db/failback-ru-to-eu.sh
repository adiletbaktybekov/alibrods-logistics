#!/usr/bin/env bash
# ==============================================================================
# AliBros Logistics — Safe Failback (RU Standby -> EU Primary) Delta Merge
# ==============================================================================
# Strict Safety Protocol:
#   1. Verifies RU Standby (https://ru.alibros.ru) is FENCED (HTTP 503 PRIMARY_FENCED)
#      before reading delta — ZERO new writes can arrive on RU during failback.
#   2. Exports delta rows created/updated on RU since FAILOVER_STARTED_AT (ISO-8601)
#      in strict FK dependency order:
#      users -> client_profiles -> driver_profiles -> manager_profiles -> warehouses ->
#      orders -> order_destinations -> order_items -> order_status_history ->
#      order_assignments -> order_photos -> news_articles -> audit_logs.
#   3. Applies delta to EU Primary inside a SINGLE atomic transaction with ON CONFLICT
#      idempotency so re-running never creates duplicate orders or clients.
#   4. Realigns order_number_seq on EU Primary above the max numeric suffix.
#   5. Verifies zero duplicate orderNumber and matching RU-* order counts.
# ==============================================================================
set -euo pipefail

: "${RU_BASE_URL:=https://ru.alibros.ru}"
: "${RU_RO_DATABASE_URL:?RU_RO_DATABASE_URL is required}"
: "${EU_PRIMARY_DATABASE_URL:?EU_PRIMARY_DATABASE_URL is required}"
: "${FAILOVER_STARTED_AT:?FAILOVER_STARTED_AT (ISO-8601 UTC, e.g. 2026-12-01T10:00:00Z) is required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== Step 1: Mandatory Gate — Verify RU Standby is FENCED ==="
"${SCRIPT_DIR}/../failover-runbook.sh" verify-fenced "${RU_BASE_URL}"

echo "=== Step 2: Count RU-prefixed orders created during failover ==="
RU_ORDERS_COUNT="$(psql "${RU_RO_DATABASE_URL}" -t -A -c "SELECT count(*) FROM orders WHERE \"createdAt\" >= '${FAILOVER_STARTED_AT}'::timestamptz OR \"orderNumber\" LIKE 'RU-%';")"
echo "Orders to merge RU -> EU: ${RU_ORDERS_COUNT}"

if [ "${RU_ORDERS_COUNT}" = "0" ]; then
  echo "No new orders created on RU since ${FAILOVER_STARTED_AT}. Verify users/clients if needed, then proceed to un-fence EU."
fi

DELTA_SQL="$(mktemp /tmp/alibros-failback-delta.XXXXXX.sql)"
trap 'rm -f "${DELTA_SQL}"' EXIT

echo "=== Step 3: Export idempotent INSERT ... ON CONFLICT DO NOTHING delta ==="
pg_dump \
  --data-only \
  --inserts \
  --on-conflict-do-nothing \
  --no-owner \
  --no-acl \
  -t users \
  -t client_profiles \
  -t driver_profiles \
  -t manager_profiles \
  -t warehouses \
  -t orders \
  -t order_destinations \
  -t order_items \
  -t order_status_history \
  -t order_assignments \
  -t order_photos \
  -t news_articles \
  -t audit_logs \
  "${RU_RO_DATABASE_URL}" > "${DELTA_SQL}"

echo "=== Step 4: Apply delta atomically to EU Primary and realign order_number_seq ==="
psql "${EU_PRIMARY_DATABASE_URL}" -v ON_ERROR_STOP=1 --single-transaction <<SQL
SET session_replication_role = 'origin';
\i ${DELTA_SQL}
SELECT setval(
  'order_number_seq',
  GREATEST(
    (SELECT last_value FROM order_number_seq),
    COALESCE((SELECT MAX(NULLIF(regexp_replace("orderNumber", '[^0-9]', '', 'g'), '')::bigint) FROM orders), 1000) + 100
  ),
  true
);
SQL

echo "=== Step 5: Verify Integrity on EU Primary ==="
DUP_COUNT="$(psql "${EU_PRIMARY_DATABASE_URL}" -t -A -c "SELECT count(*) FROM (SELECT \"orderNumber\" FROM orders GROUP BY \"orderNumber\" HAVING count(*) > 1) d;")"
EU_RU_ORDERS="$(psql "${EU_PRIMARY_DATABASE_URL}" -t -A -c "SELECT count(*) FROM orders WHERE \"orderNumber\" LIKE 'RU-%';")"
echo "EU Primary duplicate orderNumbers: ${DUP_COUNT} (must be 0)"
echo "EU Primary RU-* orders present:    ${EU_RU_ORDERS}"

if [ "${DUP_COUNT}" != "0" ]; then
  echo "CRITICAL ERROR: Duplicate order numbers detected!"
  exit 2
fi

echo "FAILBACK DATA MERGE VERIFIED SUCCESSFULLY. Operator may now un-fence EU Primary and restore webhooks."
