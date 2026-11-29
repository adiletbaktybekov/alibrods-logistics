#!/usr/bin/env python3
import sys
import os
import json

sys.path.append(os.path.dirname(os.path.abspath(__file__)))
import db_utils

def run_db_audit():
    print("=== DATABASE FINAL AUDIT PROBE ===")
    
    # 1. Read-Only flag
    neon_ro = db_utils.query_json("neon", "SELECT current_setting('default_transaction_read_only') as ro")[0]["ro"]
    standby_ro = db_utils.query_json("standby", "SELECT current_setting('default_transaction_read_only') as ro")[0]["ro"]
    print(f"Neon read_only: {neon_ro}")
    print(f"Standby read_only: {standby_ro}")
    
    # 2. Database transactions & connections
    neon_tx = db_utils.query_json("neon", "SELECT count(*)::int as cnt FROM pg_stat_activity WHERE state IN ('idle in transaction', 'active') AND pid <> pg_backend_pid()")[0]["cnt"]
    standby_tx = db_utils.query_json("standby", "SELECT count(*)::int as cnt FROM pg_stat_activity WHERE state IN ('idle in transaction', 'active') AND pid <> pg_backend_pid()")[0]["cnt"]
    print(f"Neon open/active transactions: {neon_tx}")
    print(f"Standby open/active transactions: {standby_tx}")

    # 3. Publications, Subscriptions, Slots
    neon_pubs = db_utils.query_json("neon", "SELECT pubname, puballtables FROM pg_publication")
    neon_slots = db_utils.query_json("neon", "SELECT slot_name, plugin, active, pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint as lag_bytes FROM pg_replication_slots WHERE slot_name = 'alibros_sub'")
    standby_subs = db_utils.query_json("standby", "SELECT subname, subenabled, subconninfo FROM pg_subscription WHERE subname = 'alibros_sub'")
    standby_rel = db_utils.query_json("standby", "SELECT srsubstate, count(*)::int as count FROM pg_subscription_rel GROUP BY srsubstate")
    
    print(f"Neon Publications: {neon_pubs}")
    print(f"Neon Slots: {neon_slots}")
    print(f"Standby Subscriptions: {standby_subs}")
    print(f"Standby Relation States: {standby_rel}")

    # 4. Table counts comparison across both sides
    DOMAIN_TABLES = [
        "users", "client_profiles", "driver_profiles", "manager_profiles",
        "telegram_accounts", "telegram_pairing_codes", "warehouses", "orders",
        "order_destinations", "order_items", "order_assignments",
        "order_status_history", "order_photos", "notifications", "audit_logs",
        "integration_settings", "idempotency_keys", "telegram_processed_updates",
        "rate_limit_entries", "driver_photo_sessions", "news_articles", "news_deliveries"
    ]
    print("\n--- Domain Table Row Counts & Checksums ---")
    mismatches = []
    for tbl in DOMAIN_TABLES:
        n_c = db_utils.query_json("neon", f"SELECT count(*)::int as c FROM \"{tbl}\"")[0]["c"]
        s_c = db_utils.query_json("standby", f"SELECT count(*)::int as c FROM \"{tbl}\"")[0]["c"]
        hash_sql = f"SELECT coalesce(md5(string_agg(row_data, '' ORDER BY row_data)), 'EMPTY') as chk FROM (SELECT t::text as row_data FROM \"{tbl}\" t) sub"
        n_h = db_utils.query_json("neon", hash_sql)[0]["chk"]
        s_h = db_utils.query_json("standby", hash_sql)[0]["chk"]
        match = (n_c == s_c) and (n_h == s_h)
        if not match:
            mismatches.append(tbl)
        print(f"Table {tbl:28s}: Neon={n_c:3d} (hash {n_h[:8]}), Standby={s_c:3d} (hash {s_h[:8]}) -> {'MATCH' if match else 'MISMATCH'}")
    
    # 5. Orders breakdown
    print("\n--- Orders Breakdown ---")
    neon_orders = db_utils.query_json("neon", "SELECT id, \"orderNumber\", status, \"clientId\", \"warehouseId\", \"totalBoxesCount\", \"totalPalletsCount\" FROM \"orders\" ORDER BY \"createdAt\" ASC")
    for o in neon_orders:
        print(f"Order: id={o['id']} | num={o['orderNumber']} | status={o['status']} | client={o['clientId']} | wh={o['warehouseId']} | boxes={o['totalBoxesCount']}")
        
    return {
        "neon_ro": neon_ro,
        "standby_ro": standby_ro,
        "neon_tx": neon_tx,
        "standby_tx": standby_tx,
        "mismatches": mismatches,
        "orders_count": len(neon_orders)
    }

if __name__ == "__main__":
    run_db_audit()
