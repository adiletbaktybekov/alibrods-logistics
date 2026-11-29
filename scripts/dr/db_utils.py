import os
import subprocess
import json
import urllib.parse
from typing import Dict, Any, List

ENV_PATH = "/Users/user/.gemini/antigravity/scratch/alibrods-logistics/.env.lab.final"

def get_neon_conn_str() -> str:
    if not os.path.exists(ENV_PATH):
        raise FileNotFoundError(f"Missing {ENV_PATH}")
    with open(ENV_PATH, "r") as f:
        for line in f:
            line = line.strip()
            if line.startswith("NEON_LAB_DATABASE_URL="):
                return line.split("=", 1)[1].strip("\"'")
    raise ValueError("NEON_LAB_DATABASE_URL not found in .env.lab.final")

def get_neon_env() -> Dict[str, str]:
    conn_str = get_neon_conn_str()
    p = urllib.parse.urlparse(conn_str)
    env = os.environ.copy()
    env["PGHOST"] = p.hostname or ""
    env["PGPORT"] = str(p.port or 5432)
    env["PGUSER"] = p.username or ""
    if p.password:
        env["PGPASSWORD"] = p.password
    env["PGDATABASE"] = p.path.lstrip("/") or "neondb"
    env["PGSSLMODE"] = "require"
    env["LC_ALL"] = "C"
    env["LANG"] = "C"
    return env

def get_standby_env() -> Dict[str, str]:
    env = os.environ.copy()
    env["PGHOST"] = "127.0.0.1"
    env["PGPORT"] = "5436"
    env["PGUSER"] = "alibros_admin"
    env["PGDATABASE"] = "lab_standby"
    env["PGSSLMODE"] = "disable"
    env["LC_ALL"] = "C"
    env["LANG"] = "C"
    return env

def get_target_env(target: str) -> Dict[str, str]:
    if target in ("neon", "primary"):
        return get_neon_env()
    elif target in ("standby", "local"):
        return get_standby_env()
    else:
        raise ValueError(f"Unknown target: {target}")

def run_sql(target: str, sql: str) -> subprocess.CompletedProcess:
    env = get_target_env(target)
    cmd = ["/opt/homebrew/bin/psql", "-v", "ON_ERROR_STOP=1", "-X", "-A", "-t", "-c", sql]
    res = subprocess.run(cmd, env=env, capture_output=True, text=True)
    return res

def query_json(target: str, sql: str) -> List[Dict[str, Any]]:
    clean_sql = sql.strip().rstrip(";")
    wrapped_sql = f"SELECT coalesce(json_agg(t), '[]'::json)::text FROM ({clean_sql}) t;"
    res = run_sql(target, wrapped_sql)
    if res.returncode != 0:
        raise RuntimeError(f"SQL execution error on {target}:\n{res.stderr.strip()}")
    out = res.stdout.strip()
    if not out:
        return []
    return json.loads(out)
