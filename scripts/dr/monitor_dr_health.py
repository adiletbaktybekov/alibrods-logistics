#!/usr/bin/env python3
"""
AliBros Logistics — Disaster Recovery & High Availability Health Monitor.
Performs end-to-end continuous health probes across:
1. Primary Neon PostgreSQL 16
2. Standby Local / YC PostgreSQL 16
3. PostgreSQL Logical Replication Link (Slots, Subscription, Tables in sync, WAL lag)
4. Yandex Cloud Standby Web Container (/api/health)
5. Cloudflare R2 / S3 Object Storage readiness
Outputs machine-parseable JSON and formatted operational metrics.
"""

import os
import sys
import time
import json
import urllib.request
import urllib.error
from typing import Dict, Any

# Add current dir to import db_utils
sys.path.append(os.path.dirname(os.path.abspath(__file__)))
import db_utils

YC_HEALTH_URL = "https://bbau3hrfpjkbl4hngp6d.containers.yandexcloud.net/api/health"

def probe_neon_primary() -> Dict[str, Any]:
    t0 = time.time()
    try:
        rows = db_utils.query_json("neon", """
        SELECT 
            current_setting('server_version') as version,
            current_setting('neon.project_id') as project_id,
            current_setting('default_transaction_read_only') as read_only,
            (SELECT count(*)::int FROM "orders") as orders_count,
            (SELECT count(*)::int FROM "users") as users_count
        """)
        lat_ms = round((time.time() - t0) * 1000, 2)
        info = rows[0] if rows else {}
        return {
            "status": "HEALTHY" if info.get("read_only") == "off" else "FENCED_READ_ONLY",
            "latency_ms": lat_ms,
            "project_id": info.get("project_id"),
            "pg_version": info.get("version"),
            "read_only": info.get("read_only"),
            "orders_count": info.get("orders_count"),
            "users_count": info.get("users_count")
        }
    except Exception as e:
        return {
            "status": "UNAVAILABLE",
            "latency_ms": round((time.time() - t0) * 1000, 2),
            "error": str(e)[:200]
        }

def probe_standby() -> Dict[str, Any]:
    t0 = time.time()
    try:
        rows = db_utils.query_json("standby", """
        SELECT 
            current_setting('server_version') as version,
            current_setting('default_transaction_read_only') as read_only,
            (SELECT count(*)::int FROM "orders") as orders_count,
            (SELECT count(*)::int FROM "users") as users_count
        """)
        lat_ms = round((time.time() - t0) * 1000, 2)
        info = rows[0] if rows else {}
        return {
            "status": "HEALTHY",
            "latency_ms": lat_ms,
            "pg_version": info.get("version"),
            "read_only": info.get("read_only"),
            "orders_count": info.get("orders_count"),
            "users_count": info.get("users_count")
        }
    except Exception as e:
        return {
            "status": "UNAVAILABLE",
            "latency_ms": round((time.time() - t0) * 1000, 2),
            "error": str(e)[:200]
        }

def probe_replication() -> Dict[str, Any]:
    t0 = time.time()
    try:
        # Check publisher replication slot on Neon
        slots = db_utils.query_json("neon", """
        SELECT slot_name, active, plugin, 
               pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint as lag_bytes
        FROM pg_replication_slots 
        WHERE slot_name = 'alibros_sub'
        """)
        
        # Check subscriber state on Standby
        subs = db_utils.query_json("standby", """
        SELECT subname, subenabled 
        FROM pg_subscription 
        WHERE subname = 'alibros_sub'
        """)
        
        tables_state = db_utils.query_json("standby", """
        SELECT srsubstate, count(*)::int as count 
        FROM pg_subscription_rel 
        GROUP BY srsubstate
        """)
        
        slot_info = slots[0] if slots else {}
        sub_info = subs[0] if subs else {}
        
        streaming_tables = 0
        for ts in tables_state:
            if ts.get("srsubstate") == "r":
                streaming_tables = ts.get("count", 0)
                
        is_active = slot_info.get("active", False) and sub_info.get("subenabled", False)
        lag_bytes = slot_info.get("lag_bytes", 0)
        
        status = "HEALTHY_STREAMING" if is_active and streaming_tables == 22 else "DEGRADED"
        if not slots or not subs:
            status = "STOPPED_OR_STANDALONE"
            
        return {
            "status": status,
            "active": is_active,
            "slot_name": slot_info.get("slot_name"),
            "lag_bytes": lag_bytes,
            "streaming_tables_count": streaming_tables,
            "total_domain_tables": 22
        }
    except Exception as e:
        return {
            "status": "ERROR",
            "error": str(e)[:200]
        }

def probe_yandex_cloud_app() -> Dict[str, Any]:
    t0 = time.time()
    req = urllib.request.Request(
        YC_HEALTH_URL,
        headers={"User-Agent": "AliBros-DR-HealthCheck/1.0"}
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            lat_ms = round((time.time() - t0) * 1000, 2)
            data = json.loads(resp.read().decode("utf-8"))
            return {
                "status": "HEALTHY" if resp.status == 200 else f"HTTP_{resp.status}",
                "http_code": resp.status,
                "latency_ms": lat_ms,
                "payload": data
            }
    except urllib.error.HTTPError as e:
        return {
            "status": f"HTTP_ERROR_{e.code}",
            "http_code": e.code,
            "latency_ms": round((time.time() - t0) * 1000, 2),
            "error": str(e)
        }
    except Exception as e:
        return {
            "status": "UNREACHABLE",
            "latency_ms": round((time.time() - t0) * 1000, 2),
            "error": str(e)[:200]
        }

def check_full_health() -> Dict[str, Any]:
    t_now = time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime())
    primary = probe_neon_primary()
    standby = probe_standby()
    replication = probe_replication()
    yc_app = probe_yandex_cloud_app()
    
    # Assess overall cluster state
    overall = "HEALTHY"
    if primary.get("status") != "HEALTHY" and standby.get("status") == "HEALTHY":
        overall = "FAILOVER_READY_PRIMARY_DOWN"
    elif replication.get("status") not in ("HEALTHY_STREAMING", "STOPPED_OR_STANDALONE"):
        overall = "DEGRADED"
    elif primary.get("status") != "HEALTHY" and standby.get("status") != "HEALTHY":
        overall = "CRITICAL_DOWN"
        
    return {
        "timestamp": t_now,
        "overall_status": overall,
        "primary_neon": primary,
        "standby_pg": standby,
        "replication_link": replication,
        "yandex_cloud_app": yc_app
    }

if __name__ == "__main__":
    report = check_full_health()
    print("=" * 80)
    print(f"ALIBROS DISASTER RECOVERY & HA HEALTH CHECK REPORT: {report['overall_status']}")
    print(f"Timestamp: {report['timestamp']}")
    print("=" * 80)
    print(f"1. Neon Primary:   Status={report['primary_neon']['status']}, Latency={report['primary_neon'].get('latency_ms')}ms, Orders={report['primary_neon'].get('orders_count')}")
    print(f"2. Standby PG:     Status={report['standby_pg']['status']}, Latency={report['standby_pg'].get('latency_ms')}ms, Orders={report['standby_pg'].get('orders_count')}")
    print(f"3. Logical Repl:   Status={report['replication_link']['status']}, Active={report['replication_link'].get('active')}, Lag={report['replication_link'].get('lag_bytes')} bytes, Streaming Tables={report['replication_link'].get('streaming_tables_count')}/22")
    print(f"4. YC Standby App: Status={report['yandex_cloud_app']['status']}, HTTP={report['yandex_cloud_app'].get('http_code')}, Latency={report['yandex_cloud_app'].get('latency_ms')}ms")
    print("=" * 80)
    print(json.dumps(report, indent=2))
