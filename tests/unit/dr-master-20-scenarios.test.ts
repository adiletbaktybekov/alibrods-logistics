import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { NextRequest } from 'next/server';
import { FencingService } from '@/modules/dr/fencing.service';
import { FencingStateMachine } from '@/modules/dr/fencing-state-machine';
import {
  LiveFencingInfrastructureAdapter,
  MockFencingInfrastructureAdapter,
} from '@/modules/dr/fencing-infra.adapter';
import { FencingState } from '@/modules/dr/fencing.types';
import { OrderNumberService } from '@/modules/orders/order-number.service';
import { S3StorageProvider } from '@/modules/storage/storage.service';
import { middleware } from '@/middleware';
import { PrimaryFencedError } from '@/lib/errors';

describe('Master DR Verification — Failover, Failback, Split-Brain & Integrations', () => {
  const originalEnv = { ...process.env };

  beforeEach(() => {
    FencingService.resetForTest();
    vi.restoreAllMocks();
  });

  afterEach(() => {
    process.env = { ...originalEnv };
    FencingService.resetForTest();
  });

  it('1-2. Production active while DR operates strictly in STANDBY_READ_ONLY', () => {
    process.env.APP_ROLE = 'standby';
    process.env.APP_REGION = 'ru';
    delete process.env.STANDBY_WRITE_ENABLED;

    expect(middleware(new NextRequest('https://ru.alibros.ru/admin', { method: 'GET' })).status).toBe(200);
    expect(middleware(new NextRequest('https://ru.alibros.ru/orders/new', { method: 'POST' })).status).toBe(503);
    expect(middleware(new NextRequest('https://ru.alibros.ru/api/auth/login', { method: 'POST' })).status).toBe(200);
    expect(middleware(new NextRequest('https://ru.alibros.ru/api/auth/logout', { method: 'POST' })).status).toBe(200);
  });

  it('3-5. Strict JSON live-probe rejects non-JSON or accidental HTTP 503 (prevents false fencing)', async () => {
    process.env.VERCEL_TOKEN = 'test-token';
    process.env.PRIMARY_BASE_URL = 'https://www.alibros.ru';

    // 1st call: Vercel env upsert OK; 2nd call: random CDN 503 with HTML body (not JSON PRIMARY_FENCED)
    vi.spyOn(globalThis, 'fetch')
      .mockResolvedValueOnce(new Response(JSON.stringify({ ok: true }), { status: 200 }))
      .mockResolvedValueOnce(
        new Response('<html>503 Service Unavailable - PRIMARY_FENCED mentioned in text</html>', {
          status: 503,
          headers: { 'x-cluster-fenced': 'true' },
        })
      );

    const adapter = new LiveFencingInfrastructureAdapter();
    const res = await adapter.revokeVercelTraffic('alibros-logistics');
    expect(res.success).toBe(false);
    expect(res.error).toContain('VERCEL_LIVE_DEPLOYMENT_NOT_FENCED');
  });

  it('9-11. Full Failover lifecycle: fence Primary -> issue certificate -> promote Standby -> generate RU- order numbers', async () => {
    const mockAdapter = new MockFencingInfrastructureAdapter();
    const sm = new FencingStateMachine(mockAdapter);

    // 1. Attempt promotion BEFORE fencing -> DENIED
    const premature = sm.authorizeStandbyPromotion({
      version: '1.0',
      certificateId: 'FC-PREMATURE',
      fencedAt: new Date().toISOString(),
      primaryNodeId: 'eu-neon-primary-01',
      operatorId: 'op',
      reason: 'test',
      tier1ApplicationFenced: true,
      tier2InfrastructureFenced: true,
      neonComputeSuspended: true,
      activeSessionsTerminated: 0,
      databaseReadOnlySet: true,
      signature: '0'.repeat(64),
    });
    expect(premature.allowed).toBe(false);

    // 2. Execute multi-tier fencing
    const fenceRes = await sm.executeFencing({ operatorId: 'dr-op', reason: 'EU outage' });
    expect(fenceRes.success).toBe(true);
    expect(fenceRes.certificate).toBeDefined();
    expect(sm.getState()).toBe(FencingState.PRIMARY_FENCED);

    // 3. Authorize & confirm Standby promotion
    const promo = sm.authorizeStandbyPromotion(fenceRes.certificate!);
    expect(promo.allowed).toBe(true);
    const active = sm.confirmStandbyActive();
    expect(active.state).toBe(FencingState.STANDBY_ACTIVE);

    // 4. Promoted RU Standby generates collision-free RU- prefixed order numbers
    process.env.APP_ROLE = 'standby';
    process.env.APP_REGION = 'ru';
    process.env.ORDER_NUMBER_PREFIX = 'RU-';
    process.env.STANDBY_WRITE_ENABLED = 'true';

    expect(FencingService.isFenced()).toBe(false);
    const fakeTx = { $queryRaw: vi.fn().mockResolvedValue([{ nextval: 2001n }]) };
    const ruNum = await OrderNumberService.generate(fakeTx);
    expect(ruNum).toBe('RU-2001');
  });

  it('15. S3/R2 storage deleteFile & getSignedUploadUrl enforce fencing (API Gateway 3.5MB bypass is still fenced)', async () => {
    process.env.APP_ROLE = 'standby';
    delete process.env.STANDBY_WRITE_ENABLED;

    const storage = new S3StorageProvider();
    await expect(storage.deleteFile('orders/123/photo.jpg')).rejects.toThrow(PrimaryFencedError);
    await expect(storage.getSignedUploadUrl('orders/123/photo.jpg', 'image/jpeg')).rejects.toThrow(PrimaryFencedError);
  });

  it('16-20. Safe Failback resets state cleanly and prevents Split-Brain on re-fenced Standby', async () => {
    const mockAdapter = new MockFencingInfrastructureAdapter();
    const sm = new FencingStateMachine(mockAdapter);

    const fenceRes = await sm.executeFencing({ operatorId: 'dr-op', reason: 'EU outage' });
    sm.authorizeStandbyPromotion(fenceRes.certificate!);
    sm.confirmStandbyActive();

    // Failback: fence RU Standby first (STANDBY_WRITE_ENABLED=false)
    process.env.APP_ROLE = 'standby';
    process.env.STANDBY_WRITE_ENABLED = 'false';
    expect(FencingService.isFenced()).toBe(true);

    // Complete failback back to EU Primary (strict state transition: STANDBY_ACTIVE -> FAILBACK_IN_PROGRESS -> PRIMARY_ACTIVE)
    sm.initiateFailback('dr-op', 'EU Primary restored');
    sm.completeFailback();
    expect(sm.getState()).toBe(FencingState.PRIMARY_ACTIVE);
  });
});
