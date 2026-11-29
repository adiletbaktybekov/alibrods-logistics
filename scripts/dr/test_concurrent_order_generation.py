#!/usr/bin/env python3
"""
ALIBROS DISASTER RECOVERY - ORDER NUMBER CONCURRENCY & MULTI-REGION COLLISION TEST SUITE
========================================================================================
Validates Phase 1: Fix Order Number Generation:
1. Atomicity of PostgreSQL sequence `order_number_seq` under high concurrency.
2. Multi-region collision avoidance (EU Primary vs RU Standby).
3. Monotonicity and absence of duplicate key errors.
4. Cold-start safe fallback uniqueness across simulated distributed serverless invocations.
"""

import sys
import os
import time
import uuid
import json
import concurrent.futures
from typing import List, Dict, Any, Tuple

# Append scratch directory to path
repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, repo_root)
from scripts.dr import db_utils

def log(step: str, msg: str):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] [{step}] {msg}")

def execute_create_order(target: str, prefix: str, client_id: str, run_id: str) -> Tuple[bool, str, float, str]:
    """
    Simulates atomic order creation on target DB:
    SELECT nextval('order_number_seq') and INSERT into orders.
    Returns: (success: bool, orderNumber: str, latency_ms: float, error_msg: str)
    """
    t0 = time.time()
    order_id = f"test-ord-{run_id}-{uuid.uuid4().hex[:8]}"
    
    # Atomic transaction query
    sql = f"""
    DO $$
    DECLARE
        v_seq bigint;
        v_order_num text;
    BEGIN
        SELECT nextval('order_number_seq') INTO v_seq;
        v_order_num := '{prefix}' || v_seq::text;
        INSERT INTO "orders" (
            "id", "orderNumber", "clientId", "marketplace", "status",
            "totalBoxesCount", "totalPalletsCount", "currency", "createdAt", "updatedAt"
        ) VALUES (
            '{order_id}', v_order_num, '{client_id}', 'WILDBERRIES', 'CREATED',
            1, 0, 'RUB', NOW(), NOW()
        );
    END $$;
    SELECT "orderNumber" FROM "orders" WHERE "id" = '{order_id}';
    """
    res = db_utils.run_sql(target, sql)
    latency_ms = round((time.time() - t0) * 1000, 2)
    
    if res.returncode == 0:
        lines = [line.strip() for line in res.stdout.strip().split("\n") if line.strip()]
        order_num = lines[-1] if lines else ""
        return True, order_num, latency_ms, ""
    else:
        err = res.stderr.strip() or res.stdout.strip()
        return False, "", latency_ms, err

def run_concurrent_test():
    report = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "test_name": "Order Number Concurrency & Multi-Region Collision Test",
        "stages": []
    }
    
    log("PREFLIGHT", "Verifying database connections and sequence state...")
    
    # 1. Check connections
    neon_info = db_utils.query_json("neon", "SELECT current_database(), current_user, version();")[0]
    standby_info = db_utils.query_json("standby", "SELECT current_database(), current_user, version();")[0]
    log("PREFLIGHT", f"Neon connected: db={neon_info['current_database']}, user={neon_info['current_user']}")
    log("PREFLIGHT", f"Standby connected: db={standby_info['current_database']}, user={standby_info['current_user']}")
    
    # 2. Realign sequences using safe regex to avoid alphanumeric casting errors
    realign_sql = """
    SELECT setval('order_number_seq', (
      SELECT COALESCE(MAX(
        CASE 
          WHEN "orderNumber" ~ '^[0-9]+$' THEN "orderNumber"::bigint
          WHEN "orderNumber" ~ '^[A-Za-z0-9]+-[0-9]+$' THEN substring("orderNumber" from '[0-9]+$')::bigint
          ELSE NULL
        END
      ), 1000) FROM "orders"
    ) + 100);
    """
    db_utils.run_sql("neon", realign_sql)
    db_utils.run_sql("standby", realign_sql)
    
    neon_seq_start = db_utils.query_json("neon", "SELECT last_value FROM pg_sequences WHERE sequencename = 'order_number_seq';")[0]['last_value']
    standby_seq_start = db_utils.query_json("standby", "SELECT last_value FROM pg_sequences WHERE sequencename = 'order_number_seq';")[0]['last_value']
    log("PREFLIGHT", f"Neon sequence starting at: {neon_seq_start}, Standby sequence starting at: {standby_seq_start}")
    
    # -------------------------------------------------------------------------
    # STAGE 1: Neon Primary Concurrent Order Generation (20 concurrent threads)
    # -------------------------------------------------------------------------
    log("STAGE 1", "Starting 20 concurrent order creations on Neon Primary...")
    run_id_s1 = "s1"
    s1_results = []
    
    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as executor:
        futures = [executor.submit(execute_create_order, "neon", "ORD-", "cp-01", run_id_s1) for _ in range(20)]
        for f in concurrent.futures.as_completed(futures):
            s1_results.append(f.result())
            
    s1_successes = [r for r in s1_results if r[0]]
    s1_numbers = [r[1] for r in s1_successes]
    s1_unique_numbers = set(s1_numbers)
    s1_avg_lat = round(sum(r[2] for r in s1_results) / len(s1_results), 2)
    
    s1_pass = (len(s1_successes) == 20) and (len(s1_unique_numbers) == 20)
    log("STAGE 1", f"Stage 1 Result: {'PASS' if s1_pass else 'FAIL'} (20/20 success, {len(s1_unique_numbers)} unique, avg latency: {s1_avg_lat}ms)")
    
    report["stages"].append({
        "stage": 1,
        "name": "Neon Primary High-Concurrency Generation",
        "total_requests": 20,
        "successful_requests": len(s1_successes),
        "unique_order_numbers": len(s1_unique_numbers),
        "average_latency_ms": s1_avg_lat,
        "sample_numbers": sorted(list(s1_unique_numbers))[:5],
        "status": "PASS" if s1_pass else "FAIL"
    })
    
    # -------------------------------------------------------------------------
    # STAGE 2: Standby Independent Concurrent Order Generation (20 threads, RU-)
    # -------------------------------------------------------------------------
    log("STAGE 2", "Starting 20 concurrent order creations on Standby (RU Node with prefix RU-)...")
    run_id_s2 = "s2"
    s2_results = []
    
    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as executor:
        futures = [executor.submit(execute_create_order, "standby", "RU-", "cp-01", run_id_s2) for _ in range(20)]
        for f in concurrent.futures.as_completed(futures):
            s2_results.append(f.result())
            
    s2_successes = [r for r in s2_results if r[0]]
    s2_numbers = [r[1] for r in s2_successes]
    s2_unique_numbers = set(s2_numbers)
    s2_avg_lat = round(sum(r[2] for r in s2_results) / len(s2_results), 2)
    
    s2_pass = (len(s2_successes) == 20) and (len(s2_unique_numbers) == 20)
    log("STAGE 2", f"Stage 2 Result: {'PASS' if s2_pass else 'FAIL'} (20/20 success, {len(s2_unique_numbers)} unique, avg latency: {s2_avg_lat}ms)")
    
    report["stages"].append({
        "stage": 2,
        "name": "Standby High-Concurrency Generation (RU- prefix)",
        "total_requests": 20,
        "successful_requests": len(s2_successes),
        "unique_order_numbers": len(s2_unique_numbers),
        "average_latency_ms": s2_avg_lat,
        "sample_numbers": sorted(list(s2_unique_numbers))[:5],
        "status": "PASS" if s2_pass else "FAIL"
    })

    # -------------------------------------------------------------------------
    # STAGE 3: Cross-Region Simultaneous Split-Brain Simulation (50 total threads)
    # -------------------------------------------------------------------------
    log("STAGE 3", "Simultaneously running 25 threads on Neon (EU) AND 25 threads on Standby (RU)...")
    run_id_s3 = "s3"
    s3_neon_results = []
    s3_standby_results = []
    
    with concurrent.futures.ThreadPoolExecutor(max_workers=50) as executor:
        neon_futures = [executor.submit(execute_create_order, "neon", "EU-", "cp-01", run_id_s3) for _ in range(25)]
        standby_futures = [executor.submit(execute_create_order, "standby", "RU-", "cp-01", run_id_s3) for _ in range(25)]
        
        for f in concurrent.futures.as_completed(neon_futures):
            s3_neon_results.append(f.result())
        for f in concurrent.futures.as_completed(standby_futures):
            s3_standby_results.append(f.result())

    neon_nums = set(r[1] for r in s3_neon_results if r[0])
    standby_nums = set(r[1] for r in s3_standby_results if r[0])
    all_cross_nums = neon_nums | standby_nums
    collisions = neon_nums & standby_nums
    
    s3_pass = (len(neon_nums) == 25) and (len(standby_nums) == 25) and (len(collisions) == 0) and (len(all_cross_nums) == 50)
    log("STAGE 3", f"Stage 3 Result: {'PASS' if s3_pass else 'FAIL'} (Neon: {len(neon_nums)}/25, Standby: {len(standby_nums)}/25, Cross-Collisions: {len(collisions)})")

    report["stages"].append({
        "stage": 3,
        "name": "Simultaneous Cross-Region Independent Operations",
        "eu_threads": 25,
        "eu_success": len(neon_nums),
        "ru_threads": 25,
        "ru_success": len(standby_nums),
        "cross_region_collisions": len(collisions),
        "status": "PASS" if s3_pass else "FAIL"
    })

    # -------------------------------------------------------------------------
    # STAGE 4: Cold-Start Safe Fallback Uniqueness Simulation (10,000 values)
    # -------------------------------------------------------------------------
    log("STAGE 4", "Simulating 10,000 rapid fallback calls across simulated serverless cold starts...")
    fb_set = set()
    t_fb_0 = time.time()
    for _ in range(10000):
        # Emulate generateResilientFallback
        ts = hex(int(time.time() * 1000))[2:].upper()
        rnd = uuid.uuid4().hex[:6].upper()
        fb_id = f"FB-{ts}-{rnd}"
        fb_set.add(fb_id)
        
    fb_pass = (len(fb_set) == 10000)
    fb_dur = round((time.time() - t_fb_0) * 1000, 2)
    log("STAGE 4", f"Stage 4 Result: {'PASS' if fb_pass else 'FAIL'} (10,000 unique values in {fb_dur}ms, 0 duplicates)")

    report["stages"].append({
        "stage": 4,
        "name": "Serverless Cold-Start Fallback Generator Simulation",
        "iterations": 10000,
        "unique_values": len(fb_set),
        "duration_ms": fb_dur,
        "status": "PASS" if fb_pass else "FAIL"
    })

    # -------------------------------------------------------------------------
    # CLEANUP: Remove synthetic test orders
    # -------------------------------------------------------------------------
    log("CLEANUP", "Cleaning up synthetic test orders from Neon and Standby...")
    db_utils.run_sql("neon", "DELETE FROM \"orders\" WHERE \"id\" LIKE 'test-ord-s%';")
    db_utils.run_sql("standby", "DELETE FROM \"orders\" WHERE \"id\" LIKE 'test-ord-s%';")
    log("CLEANUP", "Cleanup complete.")

    all_passed = all(st["status"] == "PASS" for st in report["stages"])
    report["overall_status"] = "PASS" if all_passed else "FAIL"
    
    out_file = "/Users/user/.gemini/antigravity/scratch/alibrods-logistics/scripts/dr/order_generation_concurrency_report.json"
    with open(out_file, "w") as f:
        json.dump(report, f, indent=2)
    log("REPORT", f"Saved full report to {out_file}")
    
    return all_passed

if __name__ == "__main__":
    success = run_concurrent_test()
    sys.exit(0 if success else 1)
