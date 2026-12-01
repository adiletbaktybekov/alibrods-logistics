#!/usr/bin/env node
/**
 * AliBros Logistics — Managed Failover Health Monitor (Anti-Flap, Zero Auto-Split-Brain)
 *
 * Design:
 * - Polls Primary (www.alibros.ru) and Standby (ru.alibros.ru) /api/health endpoints.
 * - Requires N consecutive failures (default: 3 checks x 30s = 90s confirmation window)
 *   before classifying Primary as DOWN (prevents false failover on brief network blips).
 * - NEVER auto-promotes Standby without verified Primary fencing proof.
 * - Exits with clear status codes:
 *     0 = HEALTHY (Primary UP, Standby ready)
 *     2 = PRIMARY_OUTAGE_CONFIRMED (Operator action required: execute failover-runbook.sh)
 *     3 = STANDBY_DEGRADED (Alert: DR node unhealthy)
 *
 * Usage:
 *   node scripts/dr/dr-failover-monitor.mjs --once
 *   node scripts/dr/dr-failover-monitor.mjs --checks 3 --interval-ms 30000
 */

const PRIMARY_URL = (process.env.PRIMARY_HEALTH_URL || 'https://www.alibros.ru/api/health').trim();
const STANDBY_URL = (process.env.STANDBY_HEALTH_URL || 'https://ru.alibros.ru/api/health').trim();
const TIMEOUT_MS = Number(process.env.MONITOR_TIMEOUT_MS || 8000);

const args = process.argv.slice(2);
const once = args.includes('--once');
const checksIdx = args.indexOf('--checks');
const intervalIdx = args.indexOf('--interval-ms');
const requiredChecks = once ? 1 : Number(checksIdx >= 0 ? args[checksIdx + 1] : 3);
const intervalMs = Number(intervalIdx >= 0 ? args[intervalIdx + 1] : 30000);

async function probeHealth(label, url) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  const started = Date.now();
  try {
    const res = await fetch(url, { method: 'GET', signal: controller.signal });
    clearTimeout(timer);
    const ms = Date.now() - started;
    const body = await res.json().catch(() => null);
    const healthy =
      res.status === 200 &&
      body?.status === 'healthy' &&
      body?.services?.database === 'connected';
    return {
      label,
      url,
      ok: healthy,
      httpStatus: res.status,
      latencyMs: ms,
      commit: body?.gitCommit || 'unknown',
      db: body?.services?.database || 'unknown',
      fencingState: body?.fencing?.state || 'unknown',
    };
  } catch (err) {
    clearTimeout(timer);
    return {
      label,
      url,
      ok: false,
      httpStatus: 0,
      latencyMs: Date.now() - started,
      error: err instanceof Error ? err.message : String(err),
    };
  }
}

async function main() {
  let consecutivePrimaryFailures = 0;

  for (let i = 1; i <= requiredChecks; i++) {
    const [primary, standby] = await Promise.all([
      probeHealth('PRIMARY', PRIMARY_URL),
      probeHealth('STANDBY', STANDBY_URL),
    ]);

    console.log(
      JSON.stringify({
        timestamp: new Date().toISOString(),
        attempt: `${i}/${requiredChecks}`,
        primary,
        standby,
      })
    );

    if (primary.ok) {
      consecutivePrimaryFailures = 0;
      if (!standby.ok) {
        console.error('ALERT: Primary is healthy, but DR Standby is DEGRADED!');
        process.exit(3);
      }
      if (once) {
        console.log('STATUS: OK (Primary healthy, DR Standby healthy and ready).');
        process.exit(0);
      }
    } else {
      consecutivePrimaryFailures++;
    }

    if (i < requiredChecks) {
      await new Promise((r) => setTimeout(r, intervalMs));
    }
  }

  if (consecutivePrimaryFailures >= requiredChecks) {
    console.error(
      `OUTAGE CONFIRMED: Primary failed ${consecutivePrimaryFailures}/${requiredChecks} consecutive checks.`
    );
    console.error(
      'MANAGED FAILOVER REQUIRED: Run ./infra/yandex-cloud/failover-runbook.sh promote-check after fencing Primary. Auto-promotion is intentionally disabled to guarantee zero split-brain.'
    );
    process.exit(2);
  }

  console.log('STATUS: OK (No sustained Primary outage detected).');
  process.exit(0);
}

main();
