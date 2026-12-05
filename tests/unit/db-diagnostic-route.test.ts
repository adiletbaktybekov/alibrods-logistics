import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { NextRequest } from 'next/server';

const mockQueryRaw = vi.fn();
const mockGetCurrentUser = vi.fn();

vi.mock('@/database/prisma', () => ({
  prisma: {
    $queryRaw: (...args: unknown[]) => mockQueryRaw(...args),
  },
}));

vi.mock('@/app/actions/auth', () => ({
  getCurrentUser: () => mockGetCurrentUser(),
}));

import { GET } from '@/app/api/internal/db-diagnostic/route';

describe('GET /api/internal/db-diagnostic', () => {
  const originalEnv = { ...process.env };

  beforeEach(() => {
    vi.clearAllMocks();
    process.env = {
      ...originalEnv,
      VERCEL_ENV: 'production',
      VERCEL_GIT_COMMIT_SHA: 'deadbeef1234',
      CRON_SECRET: 'test-cron-secret-value',
      DATABASE_URL:
        'postgresql://secret_user:SUPER_SECRET_PASS@ep-example-prod-123456-pooler.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require&channel_binding=require',
    };
    mockGetCurrentUser.mockResolvedValue(null);
    mockQueryRaw.mockResolvedValue([
      {
        database_name: 'neondb',
        pg_version: 'PostgreSQL 16.6 on x86_64-pc-linux-gnu',
        db_size_pretty: '34 MB',
        db_size_bytes: '35284582',
      },
    ]);
  });

  afterEach(() => {
    process.env = { ...originalEnv };
  });

  it('returns 403 when VERCEL_ENV is not production', async () => {
    process.env.VERCEL_ENV = 'preview';
    const req = new NextRequest('https://www.alibros.ru/api/internal/db-diagnostic', {
      headers: { authorization: 'Bearer test-cron-secret-value' },
    });
    const res = await GET(req);
    expect(res.status).toBe(403);
    expect(mockQueryRaw).not.toHaveBeenCalled();
  });

  it('returns 401 when unauthenticated', async () => {
    const req = new NextRequest('https://www.alibros.ru/api/internal/db-diagnostic');
    const res = await GET(req);
    expect(res.status).toBe(401);
    expect(mockQueryRaw).not.toHaveBeenCalled();
  });

  it('returns 401 for non-admin authenticated user (CLIENT/DRIVER/MANAGER)', async () => {
    mockGetCurrentUser.mockResolvedValue({
      id: 'u-1',
      role: 'MANAGER',
      email: 'mgr@example.com',
      phone: null,
    });
    const req = new NextRequest('https://www.alibros.ru/api/internal/db-diagnostic');
    const res = await GET(req);
    expect(res.status).toBe(401);
    expect(mockQueryRaw).not.toHaveBeenCalled();
  });

  it('returns safe metadata for CRON_SECRET Bearer auth and never leaks credentials', async () => {
    const req = new NextRequest('https://www.alibros.ru/api/internal/db-diagnostic', {
      headers: { authorization: 'Bearer test-cron-secret-value' },
    });
    const res = await GET(req);
    expect(res.status).toBe(200);
    const bodyText = await res.text();
    expect(bodyText).not.toContain('secret_user');
    expect(bodyText).not.toContain('SUPER_SECRET_PASS');
    expect(bodyText).not.toContain('sslmode=');
    expect(bodyText).not.toContain('postgresql://');

    const body = JSON.parse(bodyText);
    expect(body).toEqual({
      dbProvider: 'Neon',
      hostname: 'ep-example-prod-123456-pooler.c-7.eu-central-1.aws.neon.tech',
      isPooled: true,
      databaseName: 'neondb',
      pgVersion: 'PostgreSQL 16.6 on x86_64-pc-linux-gnu',
      dbSizePretty: '34 MB',
      dbSizeBytes: '35284582',
      vercelEnv: 'production',
      gitCommitSha: 'deadbeef1234',
    });
  });

  it('returns safe metadata for SUPER_ADMIN session', async () => {
    mockGetCurrentUser.mockResolvedValue({
      id: 'u-admin',
      role: 'SUPER_ADMIN',
      email: 'admin@alibros.ru',
      phone: null,
    });
    const req = new NextRequest('https://www.alibros.ru/api/internal/db-diagnostic');
    const res = await GET(req);
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.hostname).toBe('ep-example-prod-123456-pooler.c-7.eu-central-1.aws.neon.tech');
    expect(body.databaseName).toBe('neondb');
  });
});
