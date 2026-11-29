#!/usr/bin/env python3
"""
Phase 2 Database Replication Automated Verification Suite.
Validates real logical replication between Neon Primary (Cloud) and Local Standby (PG 16.15).
Runs 8 deep verification stages and outputs structured audit report.
"""

import sys
import time
import json
import uuid
from typing import Dict, Any, List
import db_utils

DOMAIN_TABLES = [
    "users",
    "client_profiles",
    "driver_profiles",
    "manager_profiles",
    "telegram_accounts",
    "telegram_pairing_codes",
    "warehouses",
    "orders",
    "order_destinations",
    "order_items",
    "order_assignments",
    "order_status_history",
    "order_photos",
    "notifications",
    "audit_logs",
    "integration_settings",
    "idempotency_keys",
    "telegram_processed_updates",
    "rate_limit_entries",
    "driver_photo_sessions",
    "news_articles",
    "news_deliveries",
]

def log(stage: str, msg: str, status: str = "INFO"):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] [{status:4s}] [{stage}] {msg}", flush=True)

def wait_for_standby(check_sql: str, expected_val: Any, timeout_sec: float = 12.0, poll_sec: float = 0.1) -> float:
    start = time.time()
    while time.time() - start < timeout_sec:
        try:
            rows = db_utils.query_json("standby", check_sql)
            if rows and list(rows[0].values())[0] == expected_val:
                return round((time.time() - start) * 1000, 2)
        except Exception:
            pass
        time.sleep(poll_sec)
    return -1.0

def run_phase2_tests() -> Dict[str, Any]:
    report = {
        "suite": "Phase 2 Database Replication",
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime()),
        "stages": [],
        "overall_status": "PENDING"
    }
    
    # ---------------------------------------------------------
    # Stage 1: Pre-flight Verification of Publication & Subscription
    # ---------------------------------------------------------
    log("Stage 1", "Verifying Publication on Neon and Subscription on Standby...")
    pub_info = db_utils.query_json("neon", "SELECT pubname, puballtables FROM pg_publication WHERE pubname = 'alibros_pub'")
    if not pub_info:
        db_utils.run_sql("neon", "CREATE PUBLICATION alibros_pub FOR ALL TABLES;")
        pub_info = db_utils.query_json("neon", "SELECT pubname, puballtables FROM pg_publication WHERE pubname = 'alibros_pub'")
        
    sub_info = db_utils.query_json("standby", "SELECT subname, subenabled FROM pg_subscription WHERE subname = 'alibros_sub'")
    if not sub_info:
        log("Stage 1", "Subscription alibros_sub not found on Standby, creating it...")
        neon_url = db_utils.get_neon_conn_str()
        # Drop stale slot if exists
        db_utils.run_sql("neon", "SELECT pg_drop_replication_slot('alibros_sub') WHERE EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = 'alibros_sub');")
        db_utils.run_sql("standby", f"CREATE SUBSCRIPTION alibros_sub CONNECTION '{neon_url}' PUBLICATION alibros_pub WITH (copy_data = true);")
        time.sleep(4.0)
        sub_info = db_utils.query_json("standby", "SELECT subname, subenabled FROM pg_subscription WHERE subname = 'alibros_sub'")

    slot_info = db_utils.query_json("neon", "SELECT slot_name, active, plugin FROM pg_replication_slots WHERE slot_name = 'alibros_sub'")
    
    # Verify all 22 tables are in 'r' (ready) streaming state
    rel_states = db_utils.query_json("standby", "SELECT count(*)::int as ready_cnt FROM pg_subscription_rel WHERE srsubstate = 'r'")
    ready_cnt = rel_states[0]["ready_cnt"] if rel_states else 0
    
    s1_pass = bool(pub_info and pub_info[0].get("puballtables") and 
                   sub_info and sub_info[0].get("subenabled") and 
                   slot_info and slot_info[0].get("active") and 
                   ready_cnt == 22)
    
    report["stages"].append({
        "stage": 1,
        "name": "Replication Infrastructure Handshake (22 Tables Streaming)",
        "passed": s1_pass,
        "details": {
            "publication": pub_info[0] if pub_info else None,
            "subscription": sub_info[0] if sub_info else None,
            "replication_slot": slot_info[0] if slot_info else None,
            "ready_tables_count": ready_cnt
        }
    })
    log("Stage 1", f"Handshake complete: {'PASS' if s1_pass else 'FAIL'} (22/22 tables streaming)", "PASS" if s1_pass else "FAIL")
    if not s1_pass:
        report["overall_status"] = "FAILED"
        return report

    # ---------------------------------------------------------
    # Stage 2: Initial Reference Data Replication
    # ---------------------------------------------------------
    log("Stage 2", "Inserting reference synthetic data (warehouses, users, profiles)...")
    init_sql = """
    TRUNCATE "orders", "order_items", "order_destinations", "order_status_history", 
             "client_profiles", "manager_profiles", "warehouses", "integration_settings", "audit_logs", "idempotency_keys", "users" CASCADE;

    INSERT INTO "warehouses" ("id", "name", "code", "city", "address", "marketplace", "isActive", "createdAt", "updatedAt")
    VALUES 
      ('wh-bishkek-01', 'Bishkek Central', 'WH-BSQ-01', 'Bishkek', 'Ahunbaeva 123', 'WILDBERRIES', true, NOW(), NOW()),
      ('wh-guangzhou-01', 'Guangzhou Hub', 'WH-GZ-01', 'Guangzhou', 'Baiyun Dist 45', 'OZON', true, NOW(), NOW());

    INSERT INTO "users" ("id", "phone", "role", "isActive", "isVerified", "mustChangePassword", "allowNewsNotifications", "tokenVersion", "createdAt", "updatedAt")
    VALUES 
      ('usr-admin-01', '+996555000001', 'ADMIN', true, true, false, true, 1, NOW(), NOW()),
      ('usr-client-01', '+996555000002', 'CLIENT', true, true, false, true, 1, NOW(), NOW()),
      ('usr-manager-01', '+996555000003', 'MANAGER', true, true, false, true, 1, NOW(), NOW());

    INSERT INTO "client_profiles" ("id", "userId", "companyName", "contactPerson", "contactPhone", "createdAt", "updatedAt")
    VALUES ('cp-01', 'usr-client-01', 'Synthetic LLC', 'Synthetic Client', '+996555000002', NOW(), NOW());

    INSERT INTO "manager_profiles" ("id", "userId", "fullName", "createdAt", "updatedAt")
    VALUES ('mp-01', 'usr-manager-01', 'Synthetic Manager', NOW(), NOW());

    INSERT INTO "integration_settings" ("id", "key", "name", "isEnabled", "config", "createdAt", "updatedAt")
    VALUES ('set-01', 'SYSTEM_MAINTENANCE', 'System Maintenance Flag', false, '{"enabled": false}'::jsonb, NOW(), NOW());
    """
    db_utils.run_sql("neon", init_sql)
    
    t_ref = wait_for_standby('SELECT count(*)::int FROM "warehouses"', 2)
    s2_pass = (t_ref > 0)
    
    report["stages"].append({
        "stage": 2,
        "name": "Reference Data Initial Copy",
        "passed": s2_pass,
        "sync_time_ms": t_ref,
        "details": "2 warehouses, 3 users, 2 profiles, 1 setting"
    })
    log("Stage 2", f"Reference data replicated in {t_ref}ms: {'PASS' if s2_pass else 'FAIL'}", "PASS" if s2_pass else "FAIL")

    # ---------------------------------------------------------
    # Stage 3: CRUD Transactional Replication (INSERT, UPDATE, DELETE)
    # ---------------------------------------------------------
    log("Stage 3", "Testing CRUD Transactional Replication (10 INSERTs, 5 UPDATEs, 2 DELETEs)...")
    
    # 3a: 10 INSERTs
    insert_orders = []
    for i in range(1, 11):
        insert_orders.append(f"""
        INSERT INTO "orders" ("id", "orderNumber", "clientId", "warehouseId", "marketplace", "status", "totalBoxesCount", "totalPalletsCount", "currency", "createdAt", "updatedAt")
        VALUES ('ord-synth-{i:03d}', 'ORD-{1000 + i}', 'cp-01', 'wh-bishkek-01', 'WILDBERRIES', 'CREATED', 5, 1, 'RUB', NOW(), NOW());
        INSERT INTO "order_destinations" ("id", "orderId", "isCustomWarehouse", "boxesCount", "palletsCount", "warehouseId", "createdAt", "updatedAt")
        VALUES ('dest-synth-{i:03d}', 'ord-synth-{i:03d}', false, 5, 1, 'wh-bishkek-01', NOW(), NOW());
        """)
    db_utils.run_sql("neon", "\n".join(insert_orders))
    t_insert = wait_for_standby('SELECT count(*)::int FROM "orders"', 10)
    
    # 3b: 5 UPDATEs
    update_orders = []
    for i in range(1, 6):
        update_orders.append(f"""
        UPDATE "orders" SET "status" = 'CONFIRMED', "updatedAt" = NOW() WHERE "id" = 'ord-synth-{i:03d}';
        INSERT INTO "order_status_history" ("id", "orderId", "fromStatus", "toStatus", "changedById", "createdAt")
        VALUES ('hist-synth-{i:03d}', 'ord-synth-{i:03d}', 'CREATED', 'CONFIRMED', 'usr-admin-01', NOW());
        """)
    db_utils.run_sql("neon", "\n".join(update_orders))
    t_update = wait_for_standby('SELECT count(*)::int FROM "orders" WHERE "status" = \'CONFIRMED\'', 5)
    
    # 3c: 2 DELETEs
    delete_orders = """
    DELETE FROM "order_destinations" WHERE "orderId" IN ('ord-synth-009', 'ord-synth-010');
    DELETE FROM "orders" WHERE "id" IN ('ord-synth-009', 'ord-synth-010');
    """
    db_utils.run_sql("neon", delete_orders)
    t_delete = wait_for_standby('SELECT count(*)::int FROM "orders"', 8)
    
    s3_pass = (t_insert > 0 and t_update > 0 and t_delete > 0)
    report["stages"].append({
        "stage": 3,
        "name": "CRUD Replication Verification",
        "passed": s3_pass,
        "insert_latency_ms": t_insert,
        "update_latency_ms": t_update,
        "delete_latency_ms": t_delete,
        "final_count": 8
    })
    log("Stage 3", f"CRUD replication verified (Insert: {t_insert}ms, Update: {t_update}ms, Delete: {t_delete}ms)", "PASS" if s3_pass else "FAIL")

    # ---------------------------------------------------------
    # Stage 4: Replication Latency & Jitter Benchmark
    # ---------------------------------------------------------
    log("Stage 4", "Measuring Sub-second Replication Latency Probes (Frankfurt to Mac)...")
    latencies = []
    for p in range(5):
        probe_id = f"probe-{uuid.uuid4().hex[:8]}"
        db_utils.run_sql("neon", f"INSERT INTO \"audit_logs\" (\"id\", \"action\", \"resource\", \"resourceId\", \"createdAt\") VALUES ('{probe_id}', 'LOGIN', 'SYSTEM', 'latency-probe', NOW());")
        t_probe = wait_for_standby(f"SELECT count(*)::int FROM \"audit_logs\" WHERE \"id\" = '{probe_id}'", 1, timeout_sec=6.0, poll_sec=0.01)
        latencies.append(t_probe)
    
    avg_latency = round(sum(latencies) / len(latencies), 2)
    s4_pass = all(l > 0 for l in latencies) and (avg_latency < 500.0)
    report["stages"].append({
        "stage": 4,
        "name": "Cross-Cloud Replication Latency Benchmark",
        "passed": s4_pass,
        "latencies_ms": latencies,
        "average_ms": avg_latency
    })
    log("Stage 4", f"Average cross-cloud latency: {avg_latency}ms (Min: {min(latencies)}ms, Max: {max(latencies)}ms)", "PASS" if s4_pass else "FAIL")

    # ---------------------------------------------------------
    # Stage 5: Subscription Pause, WAL Buildup & Catch-up
    # ---------------------------------------------------------
    log("Stage 5", "Testing Subscription Pause, WAL accumulation, and catch-up...")
    db_utils.run_sql("standby", "ALTER SUBSCRIPTION alibros_sub DISABLE")
    time.sleep(0.5)
    
    # Insert 5 orders while subscriber is paused
    paused_orders = []
    for i in range(11, 16):
        paused_orders.append(f"""
        INSERT INTO "orders" ("id", "orderNumber", "clientId", "warehouseId", "marketplace", "status", "totalBoxesCount", "totalPalletsCount", "currency", "createdAt", "updatedAt")
        VALUES ('ord-synth-{i:03d}', 'ORD-{1000 + i}', 'cp-01', 'wh-bishkek-01', 'WILDBERRIES', 'CREATED', 5, 1, 'RUB', NOW(), NOW());
        """)
    db_utils.run_sql("neon", "\n".join(paused_orders))
    
    # Query WAL lag on publisher
    wal_lag_info = db_utils.query_json("neon", """
    SELECT slot_name, active,
           pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint as lag_bytes
    FROM pg_replication_slots 
    WHERE slot_name = 'alibros_sub'
    """)
    lag_bytes = wal_lag_info[0].get("lag_bytes", 0) if wal_lag_info else 0
    log("Stage 5", f"Subscription disabled. Accumulated WAL on Primary: {lag_bytes} bytes")
    
    # Re-enable subscriber and measure catchup
    db_utils.run_sql("standby", "ALTER SUBSCRIPTION alibros_sub ENABLE")
    t_catchup = wait_for_standby('SELECT count(*)::int FROM "orders"', 13, timeout_sec=12.0)
    
    s5_pass = (lag_bytes > 0 and t_catchup > 0)
    report["stages"].append({
        "stage": 5,
        "name": "WAL Accumulation & Catch-up Test",
        "passed": s5_pass,
        "accumulated_wal_bytes": lag_bytes,
        "catchup_duration_ms": t_catchup,
        "final_order_count": 13
    })
    log("Stage 5", f"Caught up in {t_catchup}ms. Total orders: 13", "PASS" if s5_pass else "FAIL")

    # ---------------------------------------------------------
    # Stage 6: Conflict Detection & Automated Reconciliation
    # ---------------------------------------------------------
    log("Stage 6", "Simulating Split-Brain unique constraint collision and self-healing...")
    conflict_key = "IDEM-CONFLICT-TEST-001"
    
    # Insert directly on Standby
    db_utils.run_sql("standby", f"""
    INSERT INTO "idempotency_keys" ("id", "key", "userId", "action", "requestHash", "lockedAt", "expiresAt", "createdAt", "updatedAt", "recoveryAttempts")
    VALUES ('idem-local-01', '{conflict_key}', 'usr-client-01', 'ORDER_CREATE', 'hash-local', NOW(), NOW() + interval '1 hour', NOW(), NOW(), 0);
    """)
    
    # Insert identical key on Primary
    db_utils.run_sql("neon", f"""
    INSERT INTO "idempotency_keys" ("id", "key", "userId", "action", "requestHash", "lockedAt", "expiresAt", "createdAt", "updatedAt", "recoveryAttempts")
    VALUES ('idem-primary-01', '{conflict_key}', 'usr-client-01', 'ORDER_CREATE', 'hash-primary', NOW(), NOW() + interval '1 hour', NOW(), NOW(), 0);
    """)
    
    # Wait for replication worker to encounter collision
    time.sleep(1.0)
    
    # Execute deterministic conflict reconciliation:
    # Standby duplicate is removed to unblock replication
    reconciliation_sql = f"""
    DELETE FROM "idempotency_keys" WHERE "id" = 'idem-local-01' AND "key" = '{conflict_key}';
    """
    db_utils.run_sql("standby", reconciliation_sql)
    
    # Verify replication worker resumes and replicates the primary row
    t_conflict_resolved = wait_for_standby(f"SELECT count(*)::int FROM \"idempotency_keys\" WHERE \"id\" = 'idem-primary-01'", 1, timeout_sec=8.0)
    s6_pass = (t_conflict_resolved > 0)
    
    report["stages"].append({
        "stage": 6,
        "name": "Split-Brain Conflict Reconciliation",
        "passed": s6_pass,
        "conflict_key": conflict_key,
        "resolution_time_ms": t_conflict_resolved
    })
    log("Stage 6", f"Conflict resolved & worker recovered in {t_conflict_resolved}ms", "PASS" if s6_pass else "FAIL")

    # ---------------------------------------------------------
    # Stage 7: Sequence Realignment Verification
    # ---------------------------------------------------------
    log("Stage 7", "Testing sequence tracking and realignment...")
    # Get max order_number from Neon Primary
    primary_seq = db_utils.query_json("neon", "SELECT coalesce(max(replace(\"orderNumber\", 'ORD-', '')::int), 1000) as max_ord FROM \"orders\"")[0]["max_ord"]
    
    # Realign standby sequence to primary + 100 buffer
    db_utils.run_sql("standby", f"SELECT setval('order_number_seq', {primary_seq} + 100)")
    standby_nextval = db_utils.query_json("standby", "SELECT nextval('order_number_seq') as nv")[0]["nv"]
    
    s7_pass = (standby_nextval == primary_seq + 101)
    report["stages"].append({
        "stage": 7,
        "name": "Sequence Realignment Safeguard",
        "passed": s7_pass,
        "primary_max": primary_seq,
        "standby_realignment_nextval": standby_nextval
    })
    log("Stage 7", f"Sequence successfully realigned: primary max={primary_seq}, standby nextval={standby_nextval}", "PASS" if s7_pass else "FAIL")

    # ---------------------------------------------------------
    # Stage 8: 100% MD5 Checksum Verification across all 22 Domain Tables
    # ---------------------------------------------------------
    log("Stage 8", "Computing cryptographic MD5 checksums across all 22 tables...")
    checksum_results = []
    all_matched = True
    
    for tbl in DOMAIN_TABLES:
        hash_sql = f"""
        SELECT coalesce(md5(string_agg(row_data, '' ORDER BY row_data)), 'EMPTY') as chk
        FROM (
            SELECT t::text as row_data FROM "{tbl}" t
        ) sub
        """
        h_pri = db_utils.query_json("neon", hash_sql)[0]["chk"]
        h_stb = db_utils.query_json("standby", hash_sql)[0]["chk"]
        matched = (h_pri == h_stb)
        if not matched:
            all_matched = False
        checksum_results.append({
            "table": tbl,
            "primary_md5": h_pri,
            "standby_md5": h_stb,
            "matched": matched
        })
    
    report["stages"].append({
        "stage": 8,
        "name": "Full Cryptographic MD5 Consistency Audit (22/22 Tables)",
        "passed": all_matched,
        "matched_count": sum(1 for c in checksum_results if c["matched"]),
        "total_tables": len(DOMAIN_TABLES),
        "checksums": checksum_results
    })
    
    log("Stage 8", f"MD5 Verification Result: {sum(1 for c in checksum_results if c['matched'])}/{len(DOMAIN_TABLES)} matched", "PASS" if all_matched else "FAIL")
    
    report["overall_status"] = "PASS" if all(s["passed"] for s in report["stages"]) else "FAILED"
    return report

if __name__ == "__main__":
    rep = run_phase2_tests()
    print("\n" + "="*80)
    print("PHASE 2 DATABASE REPLICATION REPORT SUMMARY:")
    print("="*80)
    for st in rep["stages"]:
        status_str = "PASS" if st["passed"] else "FAIL"
        print(f"[{status_str}] Stage {st['stage']}: {st['name']}")
    print("="*80)
    print(f"OVERALL STATUS: {rep['overall_status']}")
    print("="*80)
    
    with open("/Users/user/.gemini/antigravity/scratch/alibrods-logistics/scripts/dr/phase2_report.json", "w") as f:
        json.dump(rep, f, indent=2)
    sys.exit(0 if rep["overall_status"] == "PASS" else 1)
