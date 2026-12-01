/**
 * Safe bounded retry helper for transient PostgreSQL/Neon connection drops
 * (e.g. P1017 "Server has closed the connection" on serverless idle wakeups).
 *
 * CRITICAL INVARIANT:
 * - Retries ONLY strictly read-only operations.
 * - NEVER retries mutating operations (create/update/upsert/delete/executeRaw)
 *   because a write whose connection dropped after commit would duplicate side effects.
 */

export const READ_ONLY_PRISMA_OPERATIONS = new Set<string>([
  'findUnique',
  'findUniqueOrThrow',
  'findFirst',
  'findFirstOrThrow',
  'findMany',
  'count',
  'aggregate',
  'groupBy',
]);

const TRANSIENT_PRISMA_CODES = new Set<string>(['P1017', 'P1001']);

const TRANSIENT_MESSAGE_PATTERNS = [
  'server has closed the connection',
  'connection terminated unexpectedly',
  'connection closed',
  'econnreset',
];

export function isTransientConnectionError(err: unknown): boolean {
  if (!err || typeof err !== 'object') return false;
  const code = (err as { code?: unknown }).code;
  if (typeof code === 'string' && TRANSIENT_PRISMA_CODES.has(code)) {
    return true;
  }
  const message = (err as { message?: unknown }).message;
  if (typeof message === 'string') {
    const lower = message.toLowerCase();
    return TRANSIENT_MESSAGE_PATTERNS.some((pattern) => lower.includes(pattern));
  }
  return false;
}

export function isReadOnlyPrismaOperation(operation: string): boolean {
  return READ_ONLY_PRISMA_OPERATIONS.has(operation);
}

export async function withReadRetry<T>(
  operationName: string,
  fn: () => Promise<T>,
  options: { maxRetries?: number; baseDelayMs?: number } = {}
): Promise<T> {
  const maxRetries = options.maxRetries ?? 2;
  const baseDelayMs = options.baseDelayMs ?? 150;

  if (!isReadOnlyPrismaOperation(operationName)) {
    return fn();
  }

  let attempt = 0;
  // eslint-disable-next-line no-constant-condition
  while (true) {
    try {
      return await fn();
    } catch (err) {
      if (attempt >= maxRetries || !isTransientConnectionError(err)) {
        throw err;
      }
      attempt++;
      const delayMs = baseDelayMs * attempt;
      await new Promise((resolve) => setTimeout(resolve, delayMs));
    }
  }
}
