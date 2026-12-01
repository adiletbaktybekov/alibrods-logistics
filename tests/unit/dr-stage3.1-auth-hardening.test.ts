import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { NextRequest } from 'next/server';
import { UserRole } from '@prisma/client';
import { middleware } from '@/middleware';
import { FencingService } from '@/modules/dr/fencing.service';
import { DatabaseUnavailableError, PrimaryFencedError } from '@/lib/errors';
import { signAuthToken } from '@/lib/security/jwt';

const mockCookieMap = new Map<string, string>();
const mockCookiesSet = vi.fn((name: string, value: string) => {
  mockCookieMap.set(name, value);
});
const mockCookiesDelete = vi.fn((name: string) => {
  mockCookieMap.delete(name);
});
const mockCookiesGet = vi.fn((name: string) => {
  const val = mockCookieMap.get(name);
  return val ? { name, value: val } : undefined;
});

vi.mock('next/headers', () => ({
  cookies: vi.fn(async () => ({
    get: mockCookiesGet,
    set: mockCookiesSet,
    delete: mockCookiesDelete,
  })),
}));

const mockUserFindFirst = vi.fn();
const mockUserFindUnique = vi.fn();
const mockUserUpdate = vi.fn();
const mockAuditCreate = vi.fn();

vi.mock('@/database/prisma', () => ({
  prisma: {
    user: {
      findFirst: (...args: unknown[]) => mockUserFindFirst(...args),
      findUnique: (...args: unknown[]) => mockUserFindUnique(...args),
      update: (...args: unknown[]) => mockUserUpdate(...args),
    },
    auditLog: {
      create: (...args: unknown[]) => mockAuditCreate(...args),
    },
  },
}));

const mockVerifyPassword = vi.fn();
vi.mock('@/lib/security/password', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/security/password')>();
  return {
    ...actual,
    verifyPassword: (...args: unknown[]) => mockVerifyPassword(...args),
  };
});

describe('DR Stage 3.1 — Read-Only Safe Auth, Cold-Start Resilience & Strict Fencing', () => {
  const originalEnv = { ...process.env };

  beforeEach(() => {
    FencingService.resetForTest();
    process.env.APP_ROLE = 'standby';
    process.env.APP_REGION = 'ru';
    delete process.env.STANDBY_WRITE_ENABLED;

    mockCookieMap.clear();
    mockCookiesSet.mockClear();
    mockCookiesDelete.mockClear();
    mockCookiesGet.mockClear();
    mockUserFindFirst.mockReset();
    mockUserFindUnique.mockReset();
    mockUserUpdate.mockReset();
    mockAuditCreate.mockReset();
    mockVerifyPassword.mockReset();
  });

  afterEach(() => {
    process.env = { ...originalEnv };
    FencingService.resetForTest();
  });

  it('1 & 12. SUPER_ADMIN login succeeds in STANDBY_READ_ONLY with ZERO DB writes', async () => {
    mockUserFindFirst.mockResolvedValueOnce({
      id: 'admin-1',
      role: UserRole.SUPER_ADMIN,
      phone: '+79001112233',
      email: 'admin@test.ru',
      passwordHash: 'hashed-pw',
      isActive: true,
      tokenVersion: 1,
    });
    mockVerifyPassword.mockResolvedValueOnce(true);

    // Middleware permits dedicated POST /api/auth/login (without Next-Action)
    const mwReq = new NextRequest('https://ru.alibros.ru/api/auth/login', { method: 'POST' });
    expect(middleware(mwReq).status).toBe(200);

    const { POST } = await import('@/app/api/auth/login/route');
    const req = new NextRequest('https://ru.alibros.ru/api/auth/login', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ login: '+79001112233', password: 'ValidPassword1!' }),
    });

    const res = await POST(req);
    const body = await res.json();

    expect(res.status).toBe(200);
    expect(body.success).toBe(true);
    expect(body.redirectPath).toBe('/admin');
    expect(mockCookiesSet).toHaveBeenCalledWith('alibros_token', expect.any(String), expect.objectContaining({ httpOnly: true }));
    // CRITICAL: Zero DB writes occurred in STANDBY_READ_ONLY!
    expect(mockUserUpdate).not.toHaveBeenCalled();
    expect(mockAuditCreate).not.toHaveBeenCalled();
  });

  it('2 & 9. CLIENT login redirects to /dashboard with ZERO DB writes and cannot access /admin', async () => {
    mockUserFindFirst.mockResolvedValueOnce({
      id: 'client-1',
      role: UserRole.CLIENT,
      phone: '+79004445566',
      email: 'client@test.ru',
      passwordHash: 'hashed-pw',
      isActive: true,
      tokenVersion: 1,
    });
    mockVerifyPassword.mockResolvedValueOnce(true);

    const { POST } = await import('@/app/api/auth/login/route');
    const req = new NextRequest('https://ru.alibros.ru/api/auth/login', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ login: '+79004445566', password: 'ValidPassword1!' }),
    });

    const res = await POST(req);
    const body = await res.json();

    expect(res.status).toBe(200);
    expect(body.success).toBe(true);
    expect(body.redirectPath).toBe('/dashboard');
    expect(body.role).toBe(UserRole.CLIENT);
    expect(mockUserUpdate).not.toHaveBeenCalled();
    expect(mockAuditCreate).not.toHaveBeenCalled();
  });

  it('3. Wrong password returns HTTP 401 and does NOT set auth cookie', async () => {
    mockUserFindFirst.mockResolvedValueOnce({
      id: 'admin-1',
      role: UserRole.SUPER_ADMIN,
      phone: '+79001112233',
      passwordHash: 'hashed-pw',
      isActive: true,
      tokenVersion: 1,
    });
    mockVerifyPassword.mockResolvedValueOnce(false);

    const { POST } = await import('@/app/api/auth/login/route');
    const req = new NextRequest('https://ru.alibros.ru/api/auth/login', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ login: '+79001112233', password: 'WrongPassword!' }),
    });

    const res = await POST(req);
    expect(res.status).toBe(401);
    expect(mockCookiesSet).not.toHaveBeenCalled();
  });

  it('4. Expired JWT session returns null from getCurrentUser without DB query', async () => {
    const expiredToken = await signAuthToken(
      { userId: 'admin-1', role: UserRole.SUPER_ADMIN, tokenVersion: 1 },
      '-1s'
    );
    mockCookieMap.set('alibros_token', expiredToken);

    const { getCurrentUser } = await import('@/app/actions/auth');
    const user = await getCurrentUser();

    expect(user).toBeNull();
    expect(mockUserFindUnique).not.toHaveBeenCalled();
  });

  it('5 & 6. Logout clears cookie in STANDBY_READ_ONLY (zero DB access) and re-login succeeds', async () => {
    mockCookieMap.set('alibros_token', 'existing-jwt-token');

    // Middleware permits dedicated POST /api/auth/logout (without Next-Action)
    const mwLogout = new NextRequest('https://ru.alibros.ru/api/auth/logout', { method: 'POST' });
    expect(middleware(mwLogout).status).toBe(200);

    const { POST: logoutPOST } = await import('@/app/api/auth/logout/route');
    // Simulate internal container HOSTNAME=0.0.0.0:8080 behind Yandex API Gateway
    const logoutRes = await logoutPOST(
      new NextRequest('https://0.0.0.0:8080/api/auth/logout', { method: 'POST' })
    );
    expect(logoutRes.status).toBe(303);
    expect(logoutRes.headers.get('location')).toBe('/login');
    expect(logoutRes.headers.get('location')).not.toContain('0.0.0.0');
    expect(mockCookiesDelete).toHaveBeenCalledWith('alibros_token');
    expect(mockCookieMap.has('alibros_token')).toBe(false);
    expect(mockUserUpdate).not.toHaveBeenCalled();

    // Re-login immediately afterwards
    mockUserFindFirst.mockResolvedValueOnce({
      id: 'admin-1',
      role: UserRole.SUPER_ADMIN,
      phone: '+79001112233',
      passwordHash: 'hashed-pw',
      isActive: true,
      tokenVersion: 1,
    });
    mockVerifyPassword.mockResolvedValueOnce(true);

    const { POST: loginPOST } = await import('@/app/api/auth/login/route');
    const reloginRes = await loginPOST(
      new NextRequest('https://ru.alibros.ru/api/auth/login', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ login: '+79001112233', password: 'ValidPassword1!' }),
      })
    );
    expect(reloginRes.status).toBe(200);
    expect(mockCookieMap.has('alibros_token')).toBe(true);
  });

  it('7. Cold-start DB wakeup (transient P1017) recovers via bounded retry in getCurrentUser without false logout', async () => {
    const validToken = await signAuthToken(
      { userId: 'admin-1', role: UserRole.SUPER_ADMIN, phone: '+79001112233', tokenVersion: 1 },
      '1h'
    );
    mockCookieMap.set('alibros_token', validToken);

    mockUserFindUnique
      .mockRejectedValueOnce({ code: 'P1017', message: 'Server has closed the connection.' })
      .mockResolvedValueOnce({
        id: 'admin-1',
        role: UserRole.SUPER_ADMIN,
        email: 'admin@test.ru',
        phone: '+79001112233',
        isActive: true,
        tokenVersion: 1,
      });

    const { getCurrentUser } = await import('@/app/actions/auth');
    const user = await getCurrentUser();

    expect(user).not.toBeNull();
    expect(user?.id).toBe('admin-1');
    expect(mockUserFindUnique).toHaveBeenCalledTimes(2);
    expect(mockCookiesDelete).not.toHaveBeenCalled();
  });

  it('8. Persistent DB unavailability throws DatabaseUnavailableError (503) and does NOT delete valid cookie', async () => {
    const validToken = await signAuthToken(
      { userId: 'admin-1', role: UserRole.SUPER_ADMIN, phone: '+79001112233', tokenVersion: 1 },
      '1h'
    );
    mockCookieMap.set('alibros_token', validToken);

    mockUserFindUnique.mockRejectedValue({
      code: 'P1001',
      message: "Can't reach database server",
    });

    const { getCurrentUser } = await import('@/app/actions/auth');
    await expect(getCurrentUser()).rejects.toThrow(DatabaseUnavailableError);
    expect(mockUserFindUnique).toHaveBeenCalledTimes(4); // 1 initial + 3 bounded retries
    expect(mockCookiesDelete).not.toHaveBeenCalled();
    expect(mockCookieMap.get('alibros_token')).toBe(validToken);
  }, 10000);

  it('10 & 11. Order creation, order updates, arbitrary Server Actions, and Next-Action probes remain strictly BLOCKED (503)', async () => {
    const blockedRequests = [
      new NextRequest('https://ru.alibros.ru/orders/new', { method: 'POST', headers: { 'next-action': 'create-order' } }),
      new NextRequest('https://ru.alibros.ru/admin/orders/123', { method: 'POST', headers: { 'next-action': 'update-order' } }),
      new NextRequest('https://ru.alibros.ru/register', { method: 'POST' }),
      new NextRequest('https://ru.alibros.ru/login', { method: 'POST', headers: { 'next-action': 'fencing-probe-noop' } }),
      // Even /api/auth/login MUST be blocked if Next-Action header is present
      new NextRequest('https://ru.alibros.ru/api/auth/login', { method: 'POST', headers: { 'next-action': 'hijack' } }),
      new NextRequest('https://ru.alibros.ru/api/telegram/webhook', { method: 'POST' }),
      new NextRequest('https://ru.alibros.ru/api/cron/google-sheets-sync', { method: 'POST' }),
    ];

    for (const req of blockedRequests) {
      const res = middleware(req);
      expect(res.status).toBe(503);
      expect(res.headers.get('X-Cluster-Fenced')).toBe('true');
    }

    // Service-level write gates also reject in STANDBY_READ_ONLY
    const { OrdersService } = await import('@/modules/orders/orders.service');
    await expect(
      OrdersService.createFromClient(
        { id: 'client-1', role: UserRole.CLIENT },
        { warehouseId: 'wh-1', deliveryDate: new Date(), totalBoxesCount: 1, totalPalletsCount: 0 }
      )
    ).rejects.toThrow(PrimaryFencedError);
  });
});
