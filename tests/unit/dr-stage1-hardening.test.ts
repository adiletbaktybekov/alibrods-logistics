import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { NextRequest } from 'next/server';
import { FencingService } from '@/modules/dr/fencing.service';
import { LiveFencingInfrastructureAdapter } from '@/modules/dr/fencing-infra.adapter';
import { FencingStateMachine } from '@/modules/dr/fencing-state-machine';
import {
  isEdgeClusterFenced,
  getEdgeClusterState,
  isStandbyNode,
  isStandbyWriteAuthorized,
} from '@/modules/dr/fencing-edge';
import { middleware } from '@/middleware';
import { PrimaryFencedError } from '@/lib/errors';

const mockPrismaQueryRaw = vi.fn();

vi.mock('@/database/prisma', () => ({
  prisma: {
    $queryRaw: (...args: unknown[]) => mockPrismaQueryRaw(...args),
  },
}));

describe('DR Stage 1 Hardening: Fencing, Safe Standby Default, Live Adapter & Healthcheck', () => {
  const originalEnv = { ...process.env };

  beforeEach(() => {
    FencingService.resetForTest();
    mockPrismaQueryRaw.mockReset();
    vi.restoreAllMocks();
  });

  afterEach(() => {
    process.env = { ...originalEnv };
    FencingService.resetForTest();
  });

  describe('1. Safe-by-default Standby & Explicit Write Authorization', () => {
    it('blocks writes by default when APP_ROLE=standby without STANDBY_WRITE_ENABLED=true', () => {
      process.env.APP_ROLE = 'standby';
      delete process.env.STANDBY_WRITE_ENABLED;

      expect(isStandbyNode()).toBe(true);
      expect(isStandbyWriteAuthorized()).toBe(false);
      expect(isEdgeClusterFenced()).toBe(true);
      expect(getEdgeClusterState()).toBe('STANDBY_READ_ONLY');
      expect(FencingService.isFenced()).toBe(true);
      expect(() => FencingService.assertNotFenced('Order Creation')).toThrow(PrimaryFencedError);
    });

    it('blocks writes by default when APP_REGION=ru without STANDBY_WRITE_ENABLED=true', () => {
      process.env.APP_REGION = 'ru';
      delete process.env.STANDBY_WRITE_ENABLED;

      expect(isStandbyNode()).toBe(true);
      expect(FencingService.isFenced()).toBe(true);

      const req = new NextRequest('https://ru.alibros.ru/orders/new', {
        method: 'POST',
        headers: { 'next-action': 'test-action' },
      });
      const res = middleware(req);
      expect(res.status).toBe(503);
      expect(res.headers.get('X-Cluster-Fenced')).toBe('true');
      expect(res.headers.get('X-Cluster-State')).toBe('STANDBY_READ_ONLY');
    });

    it('allows standby writes ONLY when STANDBY_WRITE_ENABLED=true AND not fenced', () => {
      process.env.APP_ROLE = 'standby';
      process.env.APP_REGION = 'ru';
      process.env.STANDBY_WRITE_ENABLED = 'true';

      expect(isEdgeClusterFenced()).toBe(false);
      expect(getEdgeClusterState()).toBe('STANDBY_ACTIVE');
      expect(FencingService.isFenced()).toBe(false);
      expect(() => FencingService.assertNotFenced('Order Creation')).not.toThrow();

      // Explicit PRIMARY_FENCED=true still overrides STANDBY_WRITE_ENABLED=true
      process.env.PRIMARY_FENCED = 'true';
      expect(FencingService.isFenced()).toBe(true);
      expect(() => FencingService.assertNotFenced('Order Creation')).toThrow(PrimaryFencedError);
    });

    it('fails CLOSED (blocks writes) if fencing state evaluation throws an unexpected error', () => {
      const sm = FencingService.getStateMachine();
      vi.spyOn(sm, 'getState').mockImplementation(() => {
        throw new Error('CORRUPTED_STATE_MACHINE');
      });

      expect(FencingService.isFenced()).toBe(true);
      expect(() => FencingService.assertNotFenced('Fail-Closed Check')).toThrow(PrimaryFencedError);
    });
  });

  describe('2. LiveFencingInfrastructureAdapter (Zero Stubs, Valid PostgreSQL SQL)', () => {
    it('setDatabaseReadOnly resolves static db name via SELECT current_database() instead of invalid ALTER DATABASE current_database()', async () => {
      const executedSql: string[] = [];
      const fakeDb = {
        $queryRawUnsafe: vi.fn().mockResolvedValue([{ db_name: 'neondb' }]),
        $executeRawUnsafe: vi.fn().mockImplementation(async (sql: string) => {
          executedSql.push(sql);
          return 0;
        }),
      };

      const adapter = new LiveFencingInfrastructureAdapter();
      const res = await adapter.setDatabaseReadOnly(fakeDb);

      expect(res.success).toBe(true);
      expect(executedSql[0]).toBe('ALTER DATABASE "neondb" SET default_transaction_read_only = on;');
      expect(executedSql[0]).not.toContain('current_database()');
    });

    it('setDatabaseReadOnly rejects unsafe database identifier (SQL injection protection)', async () => {
      const fakeDb = {
        $queryRawUnsafe: vi.fn().mockResolvedValue([{ db_name: 'bad"; DROP TABLE orders;--' }]),
        $executeRawUnsafe: vi.fn(),
      };

      const adapter = new LiveFencingInfrastructureAdapter();
      const res = await adapter.setDatabaseReadOnly(fakeDb);

      expect(res.success).toBe(false);
      expect(res.error).toContain('INVALID_DATABASE_IDENTIFIER');
      expect(fakeDb.$executeRawUnsafe).not.toHaveBeenCalled();
    });

    it('terminateActiveConnections reads actual integer count via $queryRawUnsafe (not $executeRawUnsafe)', async () => {
      const fakeDb = {
        $queryRawUnsafe: vi.fn().mockResolvedValue([{ terminated: 7 }]),
      };

      const adapter = new LiveFencingInfrastructureAdapter();
      const count = await adapter.terminateActiveConnections(fakeDb);
      expect(count).toBe(7);
      expect(fakeDb.$queryRawUnsafe).toHaveBeenCalledTimes(1);
    });

    it('revokeVercelTraffic NEVER fakes success when VERCEL_TOKEN is missing or API returns error', async () => {
      delete process.env.VERCEL_TOKEN;
      const adapter = new LiveFencingInfrastructureAdapter();
      const resMissing = await adapter.revokeVercelTraffic('alibros-logistics');
      expect(resMissing.success).toBe(false);
      expect(resMissing.error).toContain('VERCEL_TOKEN_NOT_CONFIGURED');

      process.env.VERCEL_TOKEN = 'fake-token';
      vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(
        new Response('Forbidden', { status: 403 })
      );
      const resApiErr = await adapter.revokeVercelTraffic('alibros-logistics');
      expect(resApiErr.success).toBe(false);
      expect(resApiErr.error).toContain('Vercel API HTTP 403');
    });

    it('revokeVercelTraffic returns failure when env is updated but running deployment still accepts writes (redeploy not yet active)', async () => {
      process.env.VERCEL_TOKEN = 'fake-token';
      process.env.PRIMARY_BASE_URL = 'https://www.alibros.ru';

      // 1st fetch: Vercel Env API upsert succeeds (200)
      // 2nd fetch: Live deployment probe still responds 200 (NOT 503 PRIMARY_FENCED!)
      vi.spyOn(globalThis, 'fetch')
        .mockResolvedValueOnce(new Response(JSON.stringify({ created: true }), { status: 200 }))
        .mockResolvedValueOnce(new Response('OK', { status: 200 }));

      const adapter = new LiveFencingInfrastructureAdapter();
      const res = await adapter.revokeVercelTraffic('alibros-logistics');
      expect(res.success).toBe(false);
      expect(res.error).toContain('VERCEL_LIVE_DEPLOYMENT_NOT_FENCED');
    });

    it('revokeVercelTraffic succeeds ONLY when live deployment probe confirms HTTP 503 PRIMARY_FENCED', async () => {
      process.env.VERCEL_TOKEN = 'fake-token';
      process.env.PRIMARY_BASE_URL = 'https://www.alibros.ru';

      vi.spyOn(globalThis, 'fetch')
        .mockResolvedValueOnce(new Response(JSON.stringify({ created: true }), { status: 200 }))
        .mockResolvedValueOnce(
          new Response(JSON.stringify({ error: 'PRIMARY_FENCED' }), {
            status: 503,
            headers: { 'x-cluster-fenced': 'true' },
          })
        );

      const adapter = new LiveFencingInfrastructureAdapter();
      const res = await adapter.revokeVercelTraffic('alibros-logistics');
      expect(res.success).toBe(true);
      expect(res.details?.liveDeploymentVerified503).toBe(true);
    });

    it('executes setDatabaseReadOnly STRICTLY BEFORE terminateActiveConnections and rejects forceOverride bypass', async () => {
      const callOrder: string[] = [];
      const orderedAdapter = {
        suspendPrimaryCompute: vi.fn().mockResolvedValue({ success: true, target: 'NEON' as const, operation: 'suspend' }),
        verifyComputeSuspended: vi.fn().mockResolvedValue(true),
        revokeVercelTraffic: vi.fn().mockResolvedValue({ success: true, target: 'VERCEL' as const, operation: 'revoke_traffic' }),
        setDatabaseReadOnly: vi.fn().mockImplementation(async () => {
          callOrder.push('setDatabaseReadOnly');
          return { success: true, target: 'DATABASE' as const, operation: 'set_read_only' };
        }),
        terminateActiveConnections: vi.fn().mockImplementation(async () => {
          callOrder.push('terminateActiveConnections');
          return 4;
        }),
        isNetworkReachable: vi.fn().mockResolvedValue(false),
      };

      const sm = new FencingStateMachine(orderedAdapter);
      const res = await sm.executeFencing({ operatorId: 'op-1', reason: 'order check' });
      expect(res.success).toBe(true);
      expect(callOrder).toEqual(['setDatabaseReadOnly', 'terminateActiveConnections']);

      // Verify forceOverride CANNOT bypass failed fencing
      const failingAdapter = {
        ...orderedAdapter,
        revokeVercelTraffic: vi.fn().mockResolvedValue({
          success: false,
          target: 'VERCEL' as const,
          operation: 'revoke_traffic',
          error: 'VERCEL_LIVE_DEPLOYMENT_NOT_FENCED',
        }),
      };
      const smFail = new FencingStateMachine(failingAdapter);
      const failRes = await smFail.executeFencing({
        operatorId: 'op-1',
        reason: 'override attempt',
        forceOverride: true,
      });
      expect(failRes.success).toBe(false);
      expect(failRes.certificate).toBeUndefined();
    });

    it('fail-closed / fenced standby does NOT block GET requests to public pages or /api/health', () => {
      process.env.APP_ROLE = 'standby';
      delete process.env.STANDBY_WRITE_ENABLED;

      const getHome = new NextRequest('https://ru.alibros.ru/', { method: 'GET' });
      const resHome = middleware(getHome);
      expect(resHome.status).toBe(200);
      expect(resHome.headers.get('X-Cluster-Fenced')).toBe('true');

      const getHealth = new NextRequest('https://ru.alibros.ru/api/health', { method: 'GET' });
      const resHealth = middleware(getHealth);
      expect(resHealth.status).toBe(200);
    });

    it('isNetworkReachable fails closed (returns false) when probe URL is unconfigured or unreachable', async () => {
      delete process.env.PRIMARY_HEALTH_URL;
      const adapter = new LiveFencingInfrastructureAdapter();
      expect(await adapter.isNetworkReachable('EU')).toBe(false);

      process.env.PRIMARY_HEALTH_URL = 'https://www.alibros.ru/api/health';
      vi.spyOn(globalThis, 'fetch').mockRejectedValueOnce(new Error('ECONNREFUSED'));
      expect(await adapter.isNetworkReachable('EU')).toBe(false);
    });

    it('DENIES Standby promotion when critical fencing checks fail (e.g., missing VERCEL_TOKEN or DB client)', async () => {
      delete process.env.NEON_API_KEY;
      delete process.env.VERCEL_TOKEN;
      const liveAdapter = new LiveFencingInfrastructureAdapter();
      const sm = new FencingStateMachine(liveAdapter);

      const fenceRes = await sm.executeFencing({
        operatorId: 'test-op',
        reason: 'Live adapter fail-closed test',
      });

      expect(fenceRes.success).toBe(false);
      expect(fenceRes.certificate).toBeUndefined();
      expect(fenceRes.error).toContain('Neon Fencing Failed');
      expect(fenceRes.error).toContain('Vercel Fencing Failed');

      const promo = sm.authorizeStandbyPromotion({
        version: '1.0',
        certificateId: 'FC-FAKE',
        fencedAt: new Date().toISOString(),
        primaryNodeId: 'eu-neon-primary-01',
        operatorId: 'test-op',
        reason: 'forged',
        tier1ApplicationFenced: true,
        tier2InfrastructureFenced: true,
        neonComputeSuspended: true,
        activeSessionsTerminated: 0,
        databaseReadOnlySet: true,
        signature: '0'.repeat(64),
      });
      expect(promo.allowed).toBe(false);
    });
  });

  describe('3. Telegram Relay Fencing Enforcement', () => {
    it('blocks outbound Telegram relay with HTTP 503 PRIMARY_FENCED when node is fenced', async () => {
      const { handleTelegramRelayRequest } = await import('@/integrations/telegram/relay');
      process.env.PRIMARY_FENCED = 'true';

      const req = new NextRequest('https://www.alibros.ru/api/internal/telegram-relay', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ bot: 'client', method: 'sendMessage', params: {} }),
      });

      const res = await handleTelegramRelayRequest(req);
      const body = await res.json();
      expect(res.status).toBe(503);
      expect(body.error).toBe('PRIMARY_FENCED');
    });
  });

  describe('4. /api/health Accurate Status Reporting', () => {
    it('returns HTTP 503 and status=degraded when DATABASE_URL is set and DB ping fails', async () => {
      process.env.DATABASE_URL = 'postgresql://fake:fake@localhost:5432/test';
      mockPrismaQueryRaw.mockRejectedValueOnce(new Error('Connection refused'));

      const { GET } = await import('@/app/api/health/route');
      const res = await GET();
      const body = await res.json();

      expect(res.status).toBe(503);
      expect(body.status).toBe('degraded');
      expect(body.services.database).toBe('unavailable');
    });

    it('returns HTTP 200, status=healthy, and accurate fencing metadata when DB is connected', async () => {
      process.env.DATABASE_URL = 'postgresql://fake:fake@localhost:5432/test';
      process.env.APP_ROLE = 'standby';
      process.env.APP_REGION = 'ru';
      delete process.env.STANDBY_WRITE_ENABLED;
      mockPrismaQueryRaw.mockResolvedValueOnce([{ '?column?': 1 }]);

      const { GET } = await import('@/app/api/health/route');
      const res = await GET();
      const body = await res.json();

      expect(res.status).toBe(200);
      expect(body.status).toBe('healthy');
      expect(body.services.database).toBe('connected');
      expect(body.role).toBe('standby');
      expect(body.region).toBe('ru');
      expect(body.fencing.isFenced).toBe(true);
      expect(body.fencing.writeAllowed).toBe(false);
    });
  });
});
