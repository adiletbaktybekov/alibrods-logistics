import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { NextRequest } from 'next/server';
import { middleware } from '@/middleware';
import { FencingService } from '@/modules/dr/fencing.service';
import { FencingStateMachine } from '@/modules/dr/fencing-state-machine';
import { MockFencingInfrastructureAdapter } from '@/modules/dr/fencing-infra.adapter';
import { FencingState, FencingCertificate } from '@/modules/dr/fencing.types';
import { PrimaryFencedError } from '@/lib/errors';
import { OrdersService } from '@/modules/orders/orders.service';
import { getFileStorageProvider } from '@/modules/storage/storage.service';
import { DriverPhotoService } from '@/modules/telegram/photo.service';
import { OrderStatus } from '@prisma/client';

describe('DR Phase 2: Multi-Tier Fencing & Split-Brain Prevention Suite', () => {
  let mockAdapter: MockFencingInfrastructureAdapter;
  let stateMachine: FencingStateMachine;
  const originalEnv = { ...process.env };

  beforeEach(() => {
    process.env = { ...originalEnv };
    FencingService.resetForTest();
    mockAdapter = FencingService.getMockAdapter();
    stateMachine = FencingService.getStateMachine();
    vi.clearAllMocks();
  });

  afterEach(() => {
    process.env = originalEnv;
    FencingService.resetForTest();
  });

  // --------------------------------------------------------------------------
  // Test 1: Primary active (normal state) - GET and POST work
  // --------------------------------------------------------------------------
  it('1. Primary active (normal state) - GET and POST work normally', async () => {
    expect(FencingService.isFenced()).toBe(false);
    expect(stateMachine.getState()).toBe(FencingState.PRIMARY_ACTIVE);

    // assertNotFenced does not throw
    expect(() => FencingService.assertNotFenced('Normal read/write')).not.toThrow();

    // Middleware allows GET request
    const getReq = new NextRequest('http://localhost:3000/orders', { method: 'GET' });
    const getRes = await middleware(getReq);
    expect(getRes.status).toBe(200);
    expect(getRes.headers.get('X-Cluster-Fenced')).toBeNull();

    // Middleware allows POST request
    const postReq = new NextRequest('http://localhost:3000/api/cron/google-sheets-sync', {
      method: 'POST',
    });
    const postRes = await middleware(postReq);
    expect(postRes.status).toBe(200);
  });

  // --------------------------------------------------------------------------
  // Test 2: Maintenance mode enabled - GET works, POST blocked
  // --------------------------------------------------------------------------
  it('2. Maintenance mode enabled - GET works, POST is blocked', async () => {
    process.env.MAINTENANCE_MODE = 'true';
    expect(FencingService.isFenced()).toBe(true);

    // GET request passes through with X-Cluster-Fenced header
    const getReq = new NextRequest('http://localhost:3000/orders', { method: 'GET' });
    const getRes = await middleware(getReq);
    expect(getRes.status).toBe(200);
    expect(getRes.headers.get('X-Cluster-Fenced')).toBe('true');

    // POST request is blocked with HTTP 503 PRIMARY_FENCED
    const postReq = new NextRequest('http://localhost:3000/orders', { method: 'POST' });
    const postRes = await middleware(postReq);
    expect(postRes.status).toBe(503);
    const body = await postRes.json();
    expect(body.error).toBe('PRIMARY_FENCED');
    expect(body.message).toContain('All write operations are suspended');
    expect(postRes.headers.get('X-Cluster-Fenced')).toBe('true');
  });

  // --------------------------------------------------------------------------
  // Test 3: Direct API write blocked (503 PRIMARY_FENCED)
  // --------------------------------------------------------------------------
  it('3. Direct API write attempt returns 503 PRIMARY_FENCED', async () => {
    await FencingService.enableFencing('operator-01', 'Direct API Test');
    expect(FencingService.isFenced()).toBe(true);

    const apiReq = new NextRequest('http://localhost:3000/api/telegram/webhook', {
      method: 'POST',
      body: JSON.stringify({ message: { text: 'test update' } }),
    });

    const apiRes = await middleware(apiReq);
    expect(apiRes.status).toBe(503);
    const body = await apiRes.json();
    expect(body.error).toBe('PRIMARY_FENCED');
    expect(body.state).toBe(FencingState.PRIMARY_FENCED);
  });

  // --------------------------------------------------------------------------
  // Test 4: Server Action write blocked (503 PRIMARY_FENCED)
  // --------------------------------------------------------------------------
  it('4. Server Action write attempt is blocked at edge with 503 PRIMARY_FENCED', async () => {
    await FencingService.enableFencing('operator-01', 'Server Action Test');
    expect(FencingService.isFenced()).toBe(true);

    // Edge check: Next.js Server Action sends POST with 'next-action' header
    const serverActionReq = new NextRequest('http://localhost:3000/admin/orders', {
      method: 'POST',
      headers: {
        'next-action': '7a8b9c0d1e2f3a4b',
        'content-type': 'multipart/form-data',
      },
    });

    const actionRes = await middleware(serverActionReq);
    expect(actionRes.status).toBe(503);
    const body = await actionRes.json();
    expect(body.error).toBe('PRIMARY_FENCED');

    // Code-level check: direct Server Action guard throws PrimaryFencedError
    expect(() => {
      FencingService.assertNotFenced('Server Action Order Confirmation');
    }).toThrow(PrimaryFencedError);
  });

  // --------------------------------------------------------------------------
  // Test 5: Order creation after fencing blocked
  // --------------------------------------------------------------------------
  it('5. Order creation attempt after fencing is strictly rejected', async () => {
    await FencingService.enableFencing('operator-01', 'Order creation block test');
    expect(FencingService.isFenced()).toBe(true);

    const mockClientUser = {
      id: 'client-user-01',
      role: 'CLIENT' as const,
      email: 'client@alibros.ru',
    };

    await expect(
      OrdersService.createFromClient(mockClientUser, {
        totalPalletsCount: 2,
        totalBoxesCount: 10,
      })
    ).rejects.toThrow(PrimaryFencedError);
  });

  // --------------------------------------------------------------------------
  // Test 6: Order status change blocked
  // --------------------------------------------------------------------------
  it('6. Order status change attempt after fencing is strictly rejected', async () => {
    await FencingService.enableFencing('operator-01', 'Order status change block test');
    expect(FencingService.isFenced()).toBe(true);

    const mockStaff = { id: 'staff-admin-01', role: 'ADMIN' as const, email: 'admin@alibros.ru' };

    await expect(
      OrdersService.updateStatus(mockStaff, 'order-test-123', { status: OrderStatus.CONFIRMED })
    ).rejects.toThrow(PrimaryFencedError);
  });

  // --------------------------------------------------------------------------
  // Test 7: Photo upload blocked
  // --------------------------------------------------------------------------
  it('7. Photo upload attempt after fencing is strictly rejected', async () => {
    await FencingService.enableFencing('operator-01', 'Photo upload block test');
    expect(FencingService.isFenced()).toBe(true);

    const storage = getFileStorageProvider();
    const testBuffer = Buffer.from('fake-image-bytes');

    await expect(
      storage.uploadFile({
        key: 'test.jpg',
        buffer: testBuffer,
        mimeType: 'image/jpeg',
      })
    ).rejects.toThrow(PrimaryFencedError);

    await expect(
      DriverPhotoService.processIncomingPhoto({
        driverProfileId: 'driver-01',
        orderId: 'order-1',
        photoType: 'CARGO_PICKUP' as any,
        fileSizeBytes: 1024,
        mimeType: 'image/jpeg',
      })
    ).rejects.toThrow(PrimaryFencedError);
  });

  // --------------------------------------------------------------------------
  // Test 8: Neon API down/unreachable handling - fail-safe abort
  // --------------------------------------------------------------------------
  it('8. Neon API down / unreachable - fail-safe abort, promotion not allowed', async () => {
    // Inject Neon API outage
    mockAdapter.neonApiAvailable = false;

    const result = await FencingService.enableFencing('operator-01', 'Neon down scenario');

    expect(result.success).toBe(false);
    expect(result.error).toContain('Neon Fencing Failed');
    expect(result.certificate).toBeUndefined();

    // Invariant: Promotion is strictly denied
    const status = FencingService.getStatus();
    expect(status.allowsStandbyPromotion).toBe(false);
    expect(status.currentState).toBe(FencingState.FENCING_IN_PROGRESS);

    // Attempting promotion without certificate is rejected
    const promo = stateMachine.authorizeStandbyPromotion(undefined as any);
    expect(promo.allowed).toBe(false);
    expect(promo.reason).toContain('PROMOTION_DENIED_PRIMARY_NOT_FENCED');
  });

  // --------------------------------------------------------------------------
  // Test 9: Vercel API down/unreachable handling - fail-safe abort
  // --------------------------------------------------------------------------
  it('9. Vercel API down / unreachable - fail-safe abort, promotion not allowed', async () => {
    // Inject Vercel API outage
    mockAdapter.vercelApiAvailable = false;

    const result = await FencingService.enableFencing('operator-01', 'Vercel down scenario');

    expect(result.success).toBe(false);
    expect(result.error).toContain('Vercel Fencing Failed');
    expect(result.certificate).toBeUndefined();

    // Invariant: Promotion is strictly denied
    const status = FencingService.getStatus();
    expect(status.allowsStandbyPromotion).toBe(false);
    expect(status.currentState).toBe(FencingState.FENCING_IN_PROGRESS);
  });

  // --------------------------------------------------------------------------
  // Test 10: Network partition between regions - split-brain defense
  // --------------------------------------------------------------------------
  it('10. Network partition between regions - unilateral promotion strictly forbidden', async () => {
    // Simulate inter-region partition
    mockAdapter.networkPartition = true;

    // Standby fabricates or attempts promotion without a signed certificate
    const forgedCertificate: FencingCertificate = {
      version: '1.0',
      certificateId: 'FC-FORGED-999',
      fencedAt: new Date().toISOString(),
      primaryNodeId: 'eu-neon-primary-01',
      operatorId: 'malicious-or-unaware-standby',
      reason: 'Split brain network partition',
      tier1ApplicationFenced: true,
      tier2InfrastructureFenced: true,
      neonComputeSuspended: true,
      activeSessionsTerminated: 0,
      databaseReadOnlySet: true,
      signature: 'invalid_sha256_forged_signature',
    };

    const promo = stateMachine.authorizeStandbyPromotion(forgedCertificate);
    expect(promo.allowed).toBe(false);
    expect(promo.reason).toContain('PROMOTION_DENIED_PRIMARY_NOT_FENCED');
  });

  // --------------------------------------------------------------------------
  // Test 11: Re-running fencing (idempotency)
  // --------------------------------------------------------------------------
  it('11. Re-running fencing is idempotent and preserves stable state', async () => {
    const firstCall = await FencingService.enableFencing('operator-01', 'First invocation');
    expect(firstCall.success).toBe(true);
    expect(firstCall.certificate).toBeDefined();
    const firstCertId = firstCall.certificate?.certificateId;

    // Second invocation
    const secondCall = await FencingService.enableFencing('operator-01', 'Second invocation');
    expect(secondCall.success).toBe(true);
    expect(secondCall.certificate?.certificateId).toBe(firstCertId);
    expect(stateMachine.getState()).toBe(FencingState.PRIMARY_FENCED);
  });

  // --------------------------------------------------------------------------
  // Test 12: Old Primary attempts write after failover - rejected (fenced)
  // --------------------------------------------------------------------------
  it('12. Old Primary attempts write after Standby promotion - strictly rejected', async () => {
    const fenceResult = await FencingService.enableFencing('operator-01', 'Failover trigger');
    const authPromo = stateMachine.authorizeStandbyPromotion(fenceResult.certificate!);
    expect(authPromo.allowed).toBe(true);

    // Standby becomes active
    stateMachine.confirmStandbyActive();
    expect(stateMachine.getState()).toBe(FencingState.STANDBY_ACTIVE);

    // Old Primary node receives a mutation attempt: MUST reject
    expect(FencingService.isFenced()).toBe(true);
    expect(() => {
      FencingService.assertNotFenced('Old Primary Late Write');
    }).toThrow(PrimaryFencedError);
  });

  // --------------------------------------------------------------------------
  // Test 13: Two concurrent promotion requests - mutual exclusion lock
  // --------------------------------------------------------------------------
  it('13. Concurrent promotion requests - mutual exclusion lock prevents double promotion', async () => {
    const fenceResult = await FencingService.enableFencing('operator-01', 'Concurrency test');
    const cert = fenceResult.certificate!;

    // Request 1 and Request 2 both try to authorize promotion simultaneously
    const result1 = stateMachine.authorizeStandbyPromotion(cert);
    const result2 = stateMachine.authorizeStandbyPromotion(cert);

    expect(result1.allowed).toBe(true);
    expect(result2.allowed).toBe(false);
    expect(result2.reason).toContain('CONCURRENT_PROMOTION_CONFLICT');
  });

  // --------------------------------------------------------------------------
  // Test 14: Failback after disaster
  // --------------------------------------------------------------------------
  it('14. Controlled Failback: STANDBY_ACTIVE -> FAILBACK_IN_PROGRESS -> PRIMARY_ACTIVE', async () => {
    // Failover sequence to STANDBY_ACTIVE
    const fenceResult = await FencingService.enableFencing('operator-01', 'Disaster');
    stateMachine.authorizeStandbyPromotion(fenceResult.certificate!);
    stateMachine.confirmStandbyActive();
    expect(stateMachine.getState()).toBe(FencingState.STANDBY_ACTIVE);

    // Initiate failback
    const failbackInit = stateMachine.initiateFailback('operator-01', 'Disaster resolved, re-syncing');
    expect(failbackInit.success).toBe(true);
    expect(failbackInit.state).toBe(FencingState.FAILBACK_IN_PROGRESS);

    // Complete failback
    const failbackComplete = await FencingService.completeFailback('operator-01', 'Handover to Primary complete');
    expect(failbackComplete.success).toBe(true);
    expect(stateMachine.getState()).toBe(FencingState.PRIMARY_ACTIVE);
    expect(FencingService.isFenced()).toBe(false);

    // Primary can write again
    expect(() => FencingService.assertNotFenced('Restored Primary Write')).not.toThrow();
  });

  // --------------------------------------------------------------------------
  // Test 15: Repeat failover after failback (full lifecycle repeat)
  // --------------------------------------------------------------------------
  it('15. Repeat failover after failback works cleanly and reliably', async () => {
    // Cycle 1: Failover -> Failback
    const cycle1 = await FencingService.enableFencing('op-1', 'Cycle 1 failure');
    stateMachine.authorizeStandbyPromotion(cycle1.certificate!);
    stateMachine.confirmStandbyActive();
    stateMachine.initiateFailback('op-1', 'Cycle 1 recovery');
    await FencingService.completeFailback('op-1', 'Cycle 1 done');
    expect(stateMachine.getState()).toBe(FencingState.PRIMARY_ACTIVE);

    // Cycle 2: Second disaster occurs
    const cycle2 = await FencingService.enableFencing('op-2', 'Cycle 2 failure');
    expect(cycle2.success).toBe(true);
    expect(cycle2.certificate).toBeDefined();
    expect(cycle2.certificate?.operatorId).toBe('op-2');
    expect(stateMachine.getState()).toBe(FencingState.PRIMARY_FENCED);

    // Authorize & activate Standby again
    const cycle2Promo = stateMachine.authorizeStandbyPromotion(cycle2.certificate!);
    expect(cycle2Promo.allowed).toBe(true);
    stateMachine.confirmStandbyActive();
    expect(stateMachine.getState()).toBe(FencingState.STANDBY_ACTIVE);
  });
});
