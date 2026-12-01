import crypto from 'crypto';
import { logger } from '@/lib/logger';
import { FencingInfraResult, IFencingInfrastructureAdapter } from './fencing.types';

/**
 * Mock Infrastructure Adapter for laboratory testing, simulation of network partitions,
 * and edge case fault injection without production credentials.
 */
export class MockFencingInfrastructureAdapter implements IFencingInfrastructureAdapter {
  public neonApiAvailable = true;
  public vercelApiAvailable = true;
  public networkPartition = false;
  public computeSuspended = false;
  public databaseReadOnly = false;
  public activeConnectionsCount = 12;
  public operationsLog: Array<{ operation: string; target: string; timestamp: string }> = [];

  public async suspendPrimaryCompute(projectId: string, endpointId: string): Promise<FencingInfraResult> {
    this.operationsLog.push({ operation: 'suspendPrimaryCompute', target: 'NEON', timestamp: new Date().toISOString() });
    
    if (!this.neonApiAvailable) {
      return {
        success: false,
        target: 'NEON',
        operation: 'suspend',
        error: 'NEON_API_UNAVAILABLE: Connection timed out after 5000ms',
      };
    }

    this.computeSuspended = true;
    return {
      success: true,
      target: 'NEON',
      operation: 'suspend',
      details: { projectId, endpointId, state: 'suspended' },
    };
  }

  public async verifyComputeSuspended(_projectId: string, _endpointId: string): Promise<boolean> {
    if (!this.neonApiAvailable) {
      return false;
    }
    return this.computeSuspended;
  }

  public async terminateActiveConnections(_dbClient?: unknown): Promise<number> {
    this.operationsLog.push({ operation: 'terminateActiveConnections', target: 'DATABASE', timestamp: new Date().toISOString() });
    const terminated = this.activeConnectionsCount;
    this.activeConnectionsCount = 0;
    return terminated;
  }

  public async setDatabaseReadOnly(_dbClient?: unknown): Promise<FencingInfraResult> {
    this.operationsLog.push({ operation: 'setDatabaseReadOnly', target: 'DATABASE', timestamp: new Date().toISOString() });
    this.databaseReadOnly = true;
    return {
      success: true,
      target: 'DATABASE',
      operation: 'set_read_only',
      details: { default_transaction_read_only: 'on' },
    };
  }

  public async revokeVercelTraffic(projectId: string): Promise<FencingInfraResult> {
    this.operationsLog.push({ operation: 'revokeVercelTraffic', target: 'VERCEL', timestamp: new Date().toISOString() });

    if (!this.vercelApiAvailable) {
      return {
        success: false,
        target: 'VERCEL',
        operation: 'revoke_traffic',
        error: 'VERCEL_API_UNAVAILABLE: Gateway 504 Gateway Timeout',
      };
    }

    return {
      success: true,
      target: 'VERCEL',
      operation: 'revoke_traffic',
      details: { projectId, maintenanceRuleApplied: true },
    };
  }

  public async isNetworkReachable(region: 'EU' | 'RU'): Promise<boolean> {
    if (this.networkPartition) {
      return false;
    }
    return true;
  }

  public reset(): void {
    this.neonApiAvailable = true;
    this.vercelApiAvailable = true;
    this.networkPartition = false;
    this.computeSuspended = false;
    this.databaseReadOnly = false;
    this.activeConnectionsCount = 12;
    this.operationsLog = [];
  }
}

/**
 * Production-ready Live Infrastructure Adapter.
 * Integrates directly with PostgreSQL sessions and official APIs when configured.
 */
export class LiveFencingInfrastructureAdapter implements IFencingInfrastructureAdapter {
  private neonApiKey?: string;

  constructor() {
    this.neonApiKey = process.env.NEON_API_KEY;
  }

  public async suspendPrimaryCompute(projectId: string, endpointId: string): Promise<FencingInfraResult> {
    if (!this.neonApiKey) {
      return {
        success: false,
        target: 'NEON',
        operation: 'suspend',
        error: 'NEON_API_KEY_NOT_CONFIGURED',
      };
    }

    try {
      const controller = new AbortController();
      const timeoutId = setTimeout(() => controller.abort(), 8000);

      const url = `https://console.neon.tech/api/v2/projects/${projectId}/endpoints/${endpointId}/suspend`;
      const res = await fetch(url, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${this.neonApiKey}`,
          Accept: 'application/json',
          'Content-Type': 'application/json',
        },
        signal: controller.signal,
      });

      clearTimeout(timeoutId);

      if (!res.ok) {
        const text = await res.text();
        return {
          success: false,
          target: 'NEON',
          operation: 'suspend',
          error: `Neon API HTTP ${res.status}: ${text}`,
        };
      }

      return {
        success: true,
        target: 'NEON',
        operation: 'suspend',
        details: { status: res.status },
      };
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      return {
        success: false,
        target: 'NEON',
        operation: 'suspend',
        error: `Neon API network failure: ${message}`,
      };
    }
  }

  public async verifyComputeSuspended(projectId: string, endpointId: string): Promise<boolean> {
    if (!this.neonApiKey) return false;
    try {
      const url = `https://console.neon.tech/api/v2/projects/${projectId}/endpoints/${endpointId}`;
      const res = await fetch(url, {
        headers: { Authorization: `Bearer ${this.neonApiKey}`, Accept: 'application/json' },
      });
      if (!res.ok) return false;
      const data = await res.json() as { endpoint?: { current_state?: string } };
      return data.endpoint?.current_state === 'idle';
    } catch {
      return false;
    }
  }

  public async terminateActiveConnections(dbClient?: any): Promise<number> {
    if (!dbClient || typeof dbClient.$queryRawUnsafe !== 'function') {
      logger.error('No active dbClient ($queryRawUnsafe) provided to terminateActiveConnections');
      throw new Error('NO_DB_CLIENT_FOR_SESSION_TERMINATION');
    }

    // Use $queryRawUnsafe (NOT $executeRawUnsafe) so PostgreSQL returns the actual integer count
    const rows = (await dbClient.$queryRawUnsafe(`
      SELECT count(*)::int AS terminated FROM (
        SELECT pg_terminate_backend(pid)
        FROM pg_stat_activity
        WHERE pid <> pg_backend_pid()
          AND datname = current_database()
      ) t;
    `)) as Array<{ terminated?: number | bigint }>;

    const count = rows?.[0]?.terminated;
    return Number(count ?? 0);
  }

  public async setDatabaseReadOnly(dbClient?: any): Promise<FencingInfraResult> {
    if (
      !dbClient ||
      typeof dbClient.$queryRawUnsafe !== 'function' ||
      typeof dbClient.$executeRawUnsafe !== 'function'
    ) {
      return {
        success: false,
        target: 'DATABASE',
        operation: 'set_read_only',
        error: 'NO_DB_CLIENT',
      };
    }

    try {
      // PostgreSQL ALTER DATABASE requires a static identifier, NOT current_database() function call.
      const rows = (await dbClient.$queryRawUnsafe(
        `SELECT current_database() AS db_name;`
      )) as Array<{ db_name?: string }>;
      const dbName = rows?.[0]?.db_name;

      if (!dbName || !/^[a-zA-Z_][a-zA-Z0-9_-]{0,62}$/.test(dbName)) {
        return {
          success: false,
          target: 'DATABASE',
          operation: 'set_read_only',
          error: `INVALID_DATABASE_IDENTIFIER: ${String(dbName)}`,
        };
      }

      await dbClient.$executeRawUnsafe(
        `ALTER DATABASE "${dbName}" SET default_transaction_read_only = on;`
      );
      // Defense-in-depth: also mark current_user read-only so any new session from this app role inherits it
      try {
        await dbClient.$executeRawUnsafe(
          `ALTER ROLE current_user SET default_transaction_read_only = on;`
        );
      } catch (roleErr) {
        logger.warn({ roleErr }, 'ALTER ROLE current_user read-only skipped (insufficient role privilege or managed pooler)');
      }
      return {
        success: true,
        target: 'DATABASE',
        operation: 'set_read_only',
        details: { database: dbName, default_transaction_read_only: 'on' },
      };
    } catch (err) {
      return {
        success: false,
        target: 'DATABASE',
        operation: 'set_read_only',
        error: err instanceof Error ? err.message : String(err),
      };
    }
  }

  public async revokeVercelTraffic(projectId: string): Promise<FencingInfraResult> {
    const token = process.env.VERCEL_TOKEN?.trim();
    if (!token) {
      return {
        success: false,
        target: 'VERCEL',
        operation: 'revoke_traffic',
        error: 'VERCEL_TOKEN_NOT_CONFIGURED: Cannot fence Vercel Primary automatically; promotion blocked.',
      };
    }

    if (!projectId || !projectId.trim()) {
      return {
        success: false,
        target: 'VERCEL',
        operation: 'revoke_traffic',
        error: 'VERCEL_PROJECT_ID_REQUIRED',
      };
    }

    try {
      const controller = new AbortController();
      const timeoutId = setTimeout(() => controller.abort(), 8000);
      const teamQuery = process.env.VERCEL_TEAM_ID
        ? `&teamId=${encodeURIComponent(process.env.VERCEL_TEAM_ID)}`
        : '';
      const url = `https://api.vercel.com/v10/projects/${encodeURIComponent(projectId)}/env?upsert=true${teamQuery}`;

      const res = await fetch(url, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${token}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({
          key: 'PRIMARY_FENCED',
          value: 'true',
          type: 'plain',
          target: ['production'],
        }),
        signal: controller.signal,
      });

      clearTimeout(timeoutId);

      if (!res.ok) {
        const text = await res.text().catch(() => '');
        return {
          success: false,
          target: 'VERCEL',
          operation: 'revoke_traffic',
          error: `Vercel API HTTP ${res.status}: ${text.slice(0, 200)}`,
        };
      }

      // CRITICAL VERCEL SEMANTICS:
      // Updating env via /v10/projects/{id}/env does NOT affect already-running immutable deployments!
      // If a deploy hook is configured, trigger a redeploy; regardless, we MUST actively verify
      // that the live Primary deployment actually rejects mutating requests with HTTP 503 PRIMARY_FENCED.
      const deployHookUrl = process.env.VERCEL_DEPLOY_HOOK_URL?.trim();
      if (deployHookUrl) {
        await fetch(deployHookUrl, { method: 'POST' }).catch((hookErr) => {
          logger.warn({ hookErr }, 'Failed to trigger VERCEL_DEPLOY_HOOK_URL');
        });
      }

      const primaryBaseUrl = process.env.PRIMARY_BASE_URL?.trim() ||
        (process.env.PRIMARY_HEALTH_URL?.trim()
          ? process.env.PRIMARY_HEALTH_URL.trim().replace(/\/api\/health\/?$/, '')
          : '');

      if (!primaryBaseUrl) {
        return {
          success: false,
          target: 'VERCEL',
          operation: 'revoke_traffic',
          error: 'VERCEL_LIVE_VERIFICATION_UNCONFIGURED: PRIMARY_FENCED env updated, but PRIMARY_BASE_URL/PRIMARY_HEALTH_URL is not set to verify live deployment redeploy. Promotion blocked.',
        };
      }

      const probeController = new AbortController();
      const probeTimeout = setTimeout(() => probeController.abort(), 8000);
      const probeRes = await fetch(`${primaryBaseUrl.replace(/\/+$/, '')}/login`, {
        method: 'POST',
        headers: {
          'Content-Type': 'text/plain;charset=UTF-8',
          'Next-Action': 'fencing-probe-noop',
        },
        body: '[]',
        signal: probeController.signal,
      });
      clearTimeout(probeTimeout);

      const probeBody = await probeRes.text().catch(() => '');
      const hasFencedHeader = probeRes.headers.get('x-cluster-fenced')?.toLowerCase() === 'true';
      const clusterStateHeader = probeRes.headers.get('x-cluster-state')?.trim() || '';
      let parsedErrorCode: string | undefined;
      try {
        const parsedJson = JSON.parse(probeBody) as { error?: unknown };
        if (typeof parsedJson.error === 'string') {
          parsedErrorCode = parsedJson.error;
        }
      } catch {
        parsedErrorCode = undefined;
      }

      if (
        probeRes.status !== 503 ||
        !hasFencedHeader ||
        parsedErrorCode !== 'PRIMARY_FENCED' ||
        (clusterStateHeader !== '' && clusterStateHeader !== 'PRIMARY_FENCED')
      ) {
        return {
          success: false,
          target: 'VERCEL',
          operation: 'revoke_traffic',
          error: `VERCEL_LIVE_DEPLOYMENT_NOT_FENCED: Env PRIMARY_FENCED=true was saved, but running deployment responded HTTP ${probeRes.status} (error=${parsedErrorCode || 'none'}, state=${clusterStateHeader || 'none'}). Redeploy required before promotion.`,
        };
      }

      return {
        success: true,
        target: 'VERCEL',
        operation: 'revoke_traffic',
        details: {
          projectId,
          envKey: 'PRIMARY_FENCED',
          value: 'true',
          liveDeploymentVerified503: true,
        },
      };
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      return {
        success: false,
        target: 'VERCEL',
        operation: 'revoke_traffic',
        error: `Vercel API network failure: ${message}`,
      };
    }
  }

  public async isNetworkReachable(region: 'EU' | 'RU'): Promise<boolean> {
    const probeUrl =
      region === 'EU'
        ? process.env.PRIMARY_HEALTH_URL?.trim()
        : process.env.STANDBY_HEALTH_URL?.trim();

    if (!probeUrl) {
      logger.warn({ region }, 'Health probe URL not configured; failing closed (unreachable).');
      return false;
    }

    try {
      const controller = new AbortController();
      const timeoutId = setTimeout(() => controller.abort(), 5000);
      const res = await fetch(probeUrl, {
        method: 'GET',
        signal: controller.signal,
      });
      clearTimeout(timeoutId);
      return res.ok;
    } catch (err) {
      logger.warn({ region, err }, 'Region health probe failed');
      return false;
    }
  }
}
