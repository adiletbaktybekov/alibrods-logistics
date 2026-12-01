import { describe, it, expect, vi } from 'vitest';
import {
  isTransientConnectionError,
  isReadOnlyPrismaOperation,
  withReadRetry,
} from '@/database/prisma-retry';

describe('Prisma bounded read-only retry for Neon P1017 / closed connections', () => {
  it('detects transient connection errors (P1017, P1001, closed connection message)', () => {
    expect(isTransientConnectionError({ code: 'P1017' })).toBe(true);
    expect(isTransientConnectionError({ code: 'P1001' })).toBe(true);
    expect(isTransientConnectionError(new Error('Server has closed the connection.'))).toBe(true);
    expect(isTransientConnectionError(new Error('Connection terminated unexpectedly'))).toBe(true);
    expect(isTransientConnectionError({ code: 'P2002', message: 'Unique constraint failed' })).toBe(false);
    expect(isTransientConnectionError({ code: '25P02', message: 'current transaction is aborted' })).toBe(false);
  });

  it('classifies only strictly read-only operations as retryable', () => {
    expect(isReadOnlyPrismaOperation('findFirst')).toBe(true);
    expect(isReadOnlyPrismaOperation('findUnique')).toBe(true);
    expect(isReadOnlyPrismaOperation('findMany')).toBe(true);
    expect(isReadOnlyPrismaOperation('count')).toBe(true);

    expect(isReadOnlyPrismaOperation('create')).toBe(false);
    expect(isReadOnlyPrismaOperation('update')).toBe(false);
    expect(isReadOnlyPrismaOperation('upsert')).toBe(false);
    expect(isReadOnlyPrismaOperation('delete')).toBe(false);
    expect(isReadOnlyPrismaOperation('deleteMany')).toBe(false);
    expect(isReadOnlyPrismaOperation('executeRaw')).toBe(false);
  });

  it('retries read-only operation on P1017 / closed connection up to maxRetries and succeeds', async () => {
    const fn = vi
      .fn()
      .mockRejectedValueOnce({ code: 'P1017', message: 'Server has closed the connection.' })
      .mockResolvedValueOnce({ id: 'user-1' });

    const res = await withReadRetry('findFirst', fn, { maxRetries: 2, baseDelayMs: 5 });
    expect(res).toEqual({ id: 'user-1' });
    expect(fn).toHaveBeenCalledTimes(2);
  });

  it('stops after bounded maxRetries on persistent P1017 error', async () => {
    const err = { code: 'P1017', message: 'Server has closed the connection.' };
    const fn = vi.fn().mockRejectedValue(err);

    await expect(withReadRetry('findUnique', fn, { maxRetries: 2, baseDelayMs: 5 })).rejects.toEqual(err);
    expect(fn).toHaveBeenCalledTimes(3); // 1 initial + 2 retries
  });

  it('NEVER retries mutating operations even on P1017 (preserves idempotency / avoids double writes)', async () => {
    const err = { code: 'P1017', message: 'Server has closed the connection.' };
    const fn = vi.fn().mockRejectedValue(err);

    await expect(withReadRetry('create', fn, { maxRetries: 2, baseDelayMs: 5 })).rejects.toEqual(err);
    expect(fn).toHaveBeenCalledTimes(1);
  });

  it('does NOT retry non-transient errors like P2002 on read operations', async () => {
    const err = { code: 'P2002', message: 'Unique constraint' };
    const fn = vi.fn().mockRejectedValue(err);

    await expect(withReadRetry('findFirst', fn, { maxRetries: 2, baseDelayMs: 5 })).rejects.toEqual(err);
    expect(fn).toHaveBeenCalledTimes(1);
  });
});
