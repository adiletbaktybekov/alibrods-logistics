import crypto from 'crypto';
import { NextRequest, NextResponse } from 'next/server';
import { z } from 'zod';
import { prisma } from '@/database/prisma';
import { logger } from '@/lib/logger';
import { DatabaseRateLimiter } from '@/lib/security/rate-limit';

export const ALLOWED_TELEGRAM_RELAY_BOTS = ['client', 'driver', 'manager'] as const;
export type TelegramRelayBotRole = (typeof ALLOWED_TELEGRAM_RELAY_BOTS)[number];

export const ALLOWED_TELEGRAM_RELAY_METHODS = [
  'sendMessage',
  'editMessageText',
  'sendPhoto',
  'answerCallbackQuery',
  'getMe',
  'getChat',
  'getChatMember',
  'getFile',
  'setChatMenuButton',
  'getChatMenuButton',
  'setMyCommands',
] as const;

export type TelegramRelayMethod = (typeof ALLOWED_TELEGRAM_RELAY_METHODS)[number];

const MUTATING_METHODS = new Set<TelegramRelayMethod>([
  'sendMessage',
  'editMessageText',
  'sendPhoto',
  'answerCallbackQuery',
  'setChatMenuButton',
  'setMyCommands',
]);

const relayRequestSchema = z.object({
  bot: z.enum(ALLOWED_TELEGRAM_RELAY_BOTS),
  method: z.enum(ALLOWED_TELEGRAM_RELAY_METHODS),
  params: z.record(z.unknown()).optional().default({}),
});

const IDEMPOTENCY_KEY_PATTERN = /^[a-zA-Z0-9._:-]{8,128}$/;
const REPLAY_WINDOW_MS = 5 * 60 * 1000; // ±5 minutes
const IDEMPOTENCY_TTL_MS = 5 * 60 * 1000; // 5 minutes
const IN_FLIGHT_STALE_MS = 30 * 1000; // 30s (> 3x upstream timeout) for crashed instance takeover
const MAX_MEMORY_IDEMPOTENCY_ENTRIES = 2000;
const UPSTREAM_TIMEOUT_MS = 10_000;
const DEFAULT_RATE_LIMIT_MAX = 120;
const DEFAULT_RATE_LIMIT_WINDOW_MS = 60_000;
const RELAY_IDEMPOTENCY_ACTION = 'TELEGRAM_RELAY';

export type RelayIdempotencyAcquireResult =
  | { outcome: 'acquired'; lockToken: string }
  | { outcome: 'replayed'; httpStatus: number; body: unknown }
  | { outcome: 'in_flight' }
  | { outcome: 'payload_mismatch' };

export interface TelegramRelayIdempotencyStore {
  acquire(cacheKey: string, requestHash: string, nowMs: number): Promise<RelayIdempotencyAcquireResult>;
  complete(cacheKey: string, lockToken: string, httpStatus: number, body: unknown): Promise<void>;
  release(cacheKey: string, lockToken: string): Promise<void>;
}

interface MemoryIdempotencyEntry {
  status: 'in_flight' | 'completed';
  lockToken: string;
  requestHash: string;
  httpStatus?: number;
  body?: unknown;
  lockedAt: number;
  expiresAt: number;
}

class MemoryRelayIdempotencyStore implements TelegramRelayIdempotencyStore {
  private readonly entries = new Map<string, MemoryIdempotencyEntry>();

  public clear(): void {
    this.entries.clear();
  }

  private prune(nowMs: number): void {
    for (const [key, entry] of this.entries.entries()) {
      if (entry.expiresAt <= nowMs) {
        this.entries.delete(key);
      }
    }
    if (this.entries.size >= MAX_MEMORY_IDEMPOTENCY_ENTRIES) {
      const oldestKey = this.entries.keys().next().value;
      if (oldestKey) {
        this.entries.delete(oldestKey);
      }
    }
  }

  public async acquire(
    cacheKey: string,
    requestHash: string,
    nowMs: number
  ): Promise<RelayIdempotencyAcquireResult> {
    this.prune(nowMs);
    const existing = this.entries.get(cacheKey);
    if (existing && existing.expiresAt > nowMs) {
      if (existing.status === 'completed') {
        if (existing.requestHash !== requestHash) {
          return { outcome: 'payload_mismatch' };
        }
        return {
          outcome: 'replayed',
          httpStatus: existing.httpStatus ?? 200,
          body: existing.body,
        };
      }
      // In-flight: allow takeover only if stale (crashed worker)
      if (nowMs - existing.lockedAt < IN_FLIGHT_STALE_MS) {
        return { outcome: 'in_flight' };
      }
    }

    const lockToken = crypto.randomUUID();
    this.entries.set(cacheKey, {
      status: 'in_flight',
      lockToken,
      requestHash,
      lockedAt: nowMs,
      expiresAt: nowMs + IDEMPOTENCY_TTL_MS,
    });
    return { outcome: 'acquired', lockToken };
  }

  public async complete(
    cacheKey: string,
    lockToken: string,
    httpStatus: number,
    body: unknown
  ): Promise<void> {
    const existing = this.entries.get(cacheKey);
    if (existing && existing.lockToken === lockToken) {
      this.entries.set(cacheKey, {
        ...existing,
        status: 'completed',
        httpStatus,
        body,
        expiresAt: Date.now() + IDEMPOTENCY_TTL_MS,
      });
    }
  }

  public async release(cacheKey: string, lockToken: string): Promise<void> {
    const existing = this.entries.get(cacheKey);
    if (existing && existing.lockToken === lockToken && existing.status === 'in_flight') {
      this.entries.delete(cacheKey);
    }
  }
}

interface PgIdempotencyRow {
  id: string;
  requestHash: string;
  responseStatus: number | null;
  responseBody: unknown;
  lockedAt: Date;
  expiresAt: Date;
}

/**
 * Distributed PostgreSQL idempotency store backed by the existing `idempotency_keys`
 * table (zero schema migrations required). Safe across multiple Vercel serverless
 * instances and cold starts via atomic `INSERT ... ON CONFLICT DO NOTHING` and
 * `lockToken`-guarded conditional updates.
 */
export class PostgresRelayIdempotencyStore implements TelegramRelayIdempotencyStore {
  private cachedAnchorUserId: string | null = null;

  public clearCache(): void {
    this.cachedAnchorUserId = null;
  }

  private async resolveAnchorUserId(): Promise<string> {
    if (this.cachedAnchorUserId) {
      return this.cachedAnchorUserId;
    }

    const rows = await prisma.$queryRaw<Array<{ id: string }>>`
      SELECT "id" FROM "users"
      WHERE "role" IN ('SUPER_ADMIN', 'ADMIN')
      ORDER BY "createdAt" ASC
      LIMIT 1;
    `;
    const fallbackRows =
      rows.length > 0
        ? rows
        : await prisma.$queryRaw<Array<{ id: string }>>`
            SELECT "id" FROM "users" ORDER BY "createdAt" ASC LIMIT 1;
          `;

    const anchorId = fallbackRows[0]?.id;
    if (!anchorId) {
      throw new Error('No anchor user available in PostgreSQL for distributed relay idempotency');
    }

    this.cachedAnchorUserId = anchorId;
    return anchorId;
  }

  public async acquire(
    cacheKey: string,
    requestHash: string,
    nowMs: number
  ): Promise<RelayIdempotencyAcquireResult> {
    const lockToken = crypto.randomUUID();
    const userId = await this.resolveAnchorUserId();
    const nowDate = new Date(nowMs);
    const expiresAt = new Date(nowMs + IDEMPOTENCY_TTL_MS);
    const staleCutoff = new Date(nowMs - IN_FLIGHT_STALE_MS);

    // 1. Atomic first-claim attempt (unique constraint on "key" guarantees single winner)
    const inserted = await prisma.$queryRaw<Array<{ id: string }>>`
      INSERT INTO "idempotency_keys" (
        "id", "key", "userId", "action", "requestHash", "lockToken",
        "recoveryAttempts", "responseStatus", "responseBody",
        "lockedAt", "expiresAt", "createdAt", "updatedAt"
      )
      VALUES (
        gen_random_uuid(),
        ${cacheKey},
        ${userId},
        ${RELAY_IDEMPOTENCY_ACTION},
        ${requestHash},
        ${lockToken},
        0,
        NULL,
        NULL,
        ${nowDate},
        ${expiresAt},
        ${nowDate},
        ${nowDate}
      )
      ON CONFLICT ("key") DO NOTHING
      RETURNING "id";
    `;

    if (inserted.length > 0) {
      return { outcome: 'acquired', lockToken };
    }

    // 2. Key already exists — inspect state
    const existingRows = await prisma.$queryRaw<PgIdempotencyRow[]>`
      SELECT "id", "requestHash", "responseStatus", "responseBody", "lockedAt", "expiresAt"
      FROM "idempotency_keys"
      WHERE "key" = ${cacheKey}
      LIMIT 1;
    `;

    const existing = existingRows[0];
    if (!existing) {
      // Row was just released/deleted between INSERT conflict and SELECT — retry once
      const retryInserted = await prisma.$queryRaw<Array<{ id: string }>>`
        INSERT INTO "idempotency_keys" (
          "id", "key", "userId", "action", "requestHash", "lockToken",
          "recoveryAttempts", "responseStatus", "responseBody",
          "lockedAt", "expiresAt", "createdAt", "updatedAt"
        )
        VALUES (
          gen_random_uuid(),
          ${cacheKey},
          ${userId},
          ${RELAY_IDEMPOTENCY_ACTION},
          ${requestHash},
          ${lockToken},
          0,
          NULL,
          NULL,
          ${nowDate},
          ${expiresAt},
          ${nowDate},
          ${nowDate}
        )
        ON CONFLICT ("key") DO NOTHING
        RETURNING "id";
      `;
      return retryInserted.length > 0
        ? { outcome: 'acquired', lockToken }
        : { outcome: 'in_flight' };
    }

    const existingExpiresMs = new Date(existing.expiresAt).getTime();
    const existingLockedMs = new Date(existing.lockedAt).getTime();
    const isExpired = existingExpiresMs <= nowMs;
    const isStaleInFlight = existing.responseStatus === null && existingLockedMs <= staleCutoff.getTime();

    if (!isExpired && existing.responseStatus !== null) {
      if (existing.requestHash !== requestHash) {
        return { outcome: 'payload_mismatch' };
      }
      return {
        outcome: 'replayed',
        httpStatus: existing.responseStatus,
        body: existing.responseBody,
      };
    }

    if (!isExpired && !isStaleInFlight) {
      return { outcome: 'in_flight' };
    }

    // 3. Atomic takeover for expired entry or stale crashed in-flight lock
    const takenOver = await prisma.$queryRaw<Array<{ id: string }>>`
      UPDATE "idempotency_keys"
      SET
        "lockToken" = ${lockToken},
        "requestHash" = ${requestHash},
        "responseStatus" = NULL,
        "responseBody" = NULL,
        "lockedAt" = ${nowDate},
        "expiresAt" = ${expiresAt},
        "recoveryAttempts" = "recoveryAttempts" + 1,
        "updatedAt" = ${nowDate}
      WHERE "key" = ${cacheKey}
        AND (
          "expiresAt" <= ${nowDate}
          OR ("responseStatus" IS NULL AND "lockedAt" <= ${staleCutoff})
        )
      RETURNING "id";
    `;

    if (takenOver.length > 0) {
      return { outcome: 'acquired', lockToken };
    }

    return { outcome: 'in_flight' };
  }

  public async complete(
    cacheKey: string,
    lockToken: string,
    httpStatus: number,
    body: unknown
  ): Promise<void> {
    const nowDate = new Date();
    const expiresAt = new Date(nowDate.getTime() + IDEMPOTENCY_TTL_MS);
    const bodyJson = JSON.stringify(body ?? null);

    await prisma.$executeRaw`
      UPDATE "idempotency_keys"
      SET
        "responseStatus" = ${httpStatus},
        "responseBody" = ${bodyJson}::jsonb,
        "expiresAt" = ${expiresAt},
        "updatedAt" = ${nowDate}
      WHERE "key" = ${cacheKey}
        AND "lockToken" = ${lockToken};
    `;
  }

  public async release(cacheKey: string, lockToken: string): Promise<void> {
    await prisma.$executeRaw`
      DELETE FROM "idempotency_keys"
      WHERE "key" = ${cacheKey}
        AND "lockToken" = ${lockToken}
        AND "responseStatus" IS NULL;
    `;
  }
}

const memoryIdempotencyStore = new MemoryRelayIdempotencyStore();
const postgresIdempotencyStore = new PostgresRelayIdempotencyStore();
let customStoreForTests: TelegramRelayIdempotencyStore | null = null;

function getIdempotencyStore(): TelegramRelayIdempotencyStore {
  if (customStoreForTests) {
    return customStoreForTests;
  }
  if (process.env.DATABASE_URL) {
    return postgresIdempotencyStore;
  }
  return memoryIdempotencyStore;
}

export function _setTelegramRelayIdempotencyStoreForTests(
  store: TelegramRelayIdempotencyStore | null
): void {
  customStoreForTests = store;
}

export function _resetTelegramRelayStateForTests(): void {
  customStoreForTests = null;
  memoryIdempotencyStore.clear();
  postgresIdempotencyStore.clearCache();
}

function computeRequestHash(
  bot: TelegramRelayBotRole,
  method: TelegramRelayMethod,
  params: Record<string, unknown>
): string {
  const canonical = JSON.stringify({ bot, method, params });
  return crypto.createHash('sha256').update(canonical).digest('hex');
}

function timingSafeSecretEqual(provided: string, expected: string): boolean {
  const providedHash = crypto.createHash('sha256').update(provided).digest();
  const expectedHash = crypto.createHash('sha256').update(expected).digest();
  return crypto.timingSafeEqual(providedHash, expectedHash);
}

function isHttpsRequest(request: NextRequest): boolean {
  const forwardedProto = request.headers.get('x-forwarded-proto');
  if (forwardedProto) {
    const primaryProto = forwardedProto.split(',')[0]?.trim().toLowerCase();
    return primaryProto === 'https';
  }
  try {
    return new URL(request.url).protocol === 'https:';
  } catch {
    return false;
  }
}

/**
 * Resolves bot token strictly on relay side (tokens never leave relay host).
 * Preserves priority of role-specific tokens with backwards-compatible fallback
 * to TELEGRAM_BOT_TOKEN (matching TelegramBotClient and Mini App auth).
 */
export function resolveBotToken(bot: TelegramRelayBotRole): string {
  const fallbackToken = process.env.TELEGRAM_BOT_TOKEN?.trim() || '';
  switch (bot) {
    case 'client':
      return process.env.TELEGRAM_CLIENT_BOT_TOKEN?.trim() || fallbackToken;
    case 'driver':
      return process.env.TELEGRAM_DRIVER_BOT_TOKEN?.trim() || fallbackToken;
    case 'manager':
      return process.env.TELEGRAM_MANAGER_BOT_TOKEN?.trim() || fallbackToken;
  }
}

export async function handleTelegramRelayRequest(request: NextRequest): Promise<NextResponse> {
  const startedAt = Date.now();

  // 0. Block outbound Telegram relay when node is fenced (prevents duplicate notifications during DR)
  if (process.env.PRIMARY_FENCED === 'true' || process.env.MAINTENANCE_MODE === 'true') {
    logger.warn({ event: 'TELEGRAM_RELAY_REJECTED', reason: 'node_fenced' });
    return NextResponse.json(
      { ok: false, error: 'PRIMARY_FENCED', description: 'Node is fenced for Disaster Recovery' },
      { status: 503 }
    );
  }

  // 1. Enforce HTTPS in production
  if (process.env.NODE_ENV === 'production' && !isHttpsRequest(request)) {
    logger.warn({ event: 'TELEGRAM_RELAY_REJECTED', reason: 'https_required' });
    return NextResponse.json(
      { ok: false, description: 'HTTPS is required for Telegram relay' },
      { status: 403 }
    );
  }

  // 2. Fail closed if relay secret is not configured
  const expectedSecret = process.env.TELEGRAM_RELAY_SECRET?.trim() || '';
  if (expectedSecret.length < 24) {
    logger.warn({ event: 'TELEGRAM_RELAY_DISABLED', reason: 'secret_not_configured' });
    return NextResponse.json(
      { ok: false, description: 'Telegram relay is not enabled' },
      { status: 503 }
    );
  }

  // 3. Authenticate Bearer token using constant-time comparison
  const authHeader = request.headers.get('authorization') || '';
  const bearerMatch = /^Bearer\s+(.+)$/i.exec(authHeader);
  const providedSecret = bearerMatch?.[1]?.trim() || '';
  if (!providedSecret || !timingSafeSecretEqual(providedSecret, expectedSecret)) {
    logger.warn({ event: 'TELEGRAM_RELAY_UNAUTHORIZED', reason: 'invalid_bearer_token' });
    return NextResponse.json(
      { ok: false, description: 'Unauthorized' },
      { status: 401 }
    );
  }

  // 4. Validate timestamp to block stale replay attacks
  const rawTimestamp = request.headers.get('x-relay-timestamp')?.trim();
  if (!rawTimestamp || !/^\d{10,16}$/.test(rawTimestamp)) {
    logger.warn({ event: 'TELEGRAM_RELAY_REJECTED', reason: 'missing_or_invalid_timestamp' });
    return NextResponse.json(
      { ok: false, description: 'Missing or invalid X-Relay-Timestamp header' },
      { status: 401 }
    );
  }
  const timestampMs = Number(rawTimestamp);
  const now = Date.now();
  if (!Number.isFinite(timestampMs) || Math.abs(now - timestampMs) > REPLAY_WINDOW_MS) {
    logger.warn({ event: 'TELEGRAM_RELAY_REJECTED', reason: 'replay_window_exceeded' });
    return NextResponse.json(
      { ok: false, description: 'Request timestamp outside allowed replay window' },
      { status: 401 }
    );
  }

  // 5. Parse and validate JSON payload against strict bot & method allowlists
  let rawBody: unknown;
  try {
    rawBody = await request.json();
  } catch {
    return NextResponse.json(
      { ok: false, description: 'Invalid JSON payload' },
      { status: 400 }
    );
  }

  const parsed = relayRequestSchema.safeParse(rawBody);
  if (!parsed.success) {
    logger.warn({ event: 'TELEGRAM_RELAY_INVALID_PAYLOAD' });
    return NextResponse.json(
      { ok: false, description: 'Invalid bot or disallowed Telegram API method' },
      { status: 400 }
    );
  }

  const { bot, method, params } = parsed.data;

  // 6. Rate limiting
  const maxRequests = Math.max(
    1,
    Number(process.env.TELEGRAM_RELAY_RATE_LIMIT_MAX || DEFAULT_RATE_LIMIT_MAX) || DEFAULT_RATE_LIMIT_MAX
  );
  const rateLimit = await DatabaseRateLimiter.consume(
    `telegram-relay:${bot}`,
    maxRequests,
    DEFAULT_RATE_LIMIT_WINDOW_MS
  );
  if (!rateLimit.allowed) {
    const retryAfterSec = Math.max(1, Math.ceil((rateLimit.resetAt - Date.now()) / 1000));
    logger.warn({
      event: 'TELEGRAM_RELAY_RATE_LIMITED',
      bot,
      method,
      retryAfterSec,
    });
    return NextResponse.json(
      { ok: false, description: 'Rate limit exceeded' },
      {
        status: 429,
        headers: { 'Retry-After': String(retryAfterSec) },
      }
    );
  }

  // 7. Distributed PostgreSQL idempotency / duplicate delivery protection
  const idempotencyKey = request.headers.get('x-idempotency-key')?.trim() || '';
  if (MUTATING_METHODS.has(method) && !IDEMPOTENCY_KEY_PATTERN.test(idempotencyKey)) {
    return NextResponse.json(
      { ok: false, description: 'Valid X-Idempotency-Key header is required for mutating methods' },
      { status: 400 }
    );
  }
  if (idempotencyKey && !IDEMPOTENCY_KEY_PATTERN.test(idempotencyKey)) {
    return NextResponse.json(
      { ok: false, description: 'Invalid X-Idempotency-Key format' },
      { status: 400 }
    );
  }

  const store = getIdempotencyStore();
  const cacheKey = idempotencyKey ? `telegram-relay:${bot}:${method}:${idempotencyKey}` : '';
  let lockToken = '';

  if (cacheKey) {
    const requestHash = computeRequestHash(bot, method, params);
    let acquireResult: RelayIdempotencyAcquireResult;
    try {
      acquireResult = await store.acquire(cacheKey, requestHash, now);
    } catch (err) {
      logger.error({
        event: 'TELEGRAM_RELAY_IDEMPOTENCY_STORE_ERROR',
        bot,
        method,
        errorName: err instanceof Error ? err.name : 'UnknownError',
      });
      return NextResponse.json(
        { ok: false, description: 'Idempotency coordination unavailable' },
        { status: 503 }
      );
    }

    if (acquireResult.outcome === 'in_flight') {
      logger.warn({
        event: 'TELEGRAM_RELAY_DUPLICATE_IN_FLIGHT',
        bot,
        method,
        idempotencyKey,
      });
      return NextResponse.json(
        { ok: false, description: 'Duplicate request is already in progress' },
        { status: 409, headers: { 'Retry-After': '2' } }
      );
    }

    if (acquireResult.outcome === 'payload_mismatch') {
      logger.warn({
        event: 'TELEGRAM_RELAY_IDEMPOTENCY_CONFLICT',
        bot,
        method,
        idempotencyKey,
      });
      return NextResponse.json(
        { ok: false, description: 'Idempotency key reused with a different payload' },
        { status: 409 }
      );
    }

    if (acquireResult.outcome === 'replayed') {
      logger.info({
        event: 'TELEGRAM_RELAY_REPLAYED',
        bot,
        method,
        idempotencyKey,
        httpStatus: acquireResult.httpStatus,
        durationMs: Date.now() - startedAt,
      });
      return NextResponse.json(acquireResult.body, {
        status: acquireResult.httpStatus,
        headers: { 'X-Relay-Replayed': 'true' },
      });
    }

    lockToken = acquireResult.lockToken;
  }

  // 8. Resolve bot token strictly on relay side (with backwards-compatible fallback)
  const botToken = resolveBotToken(bot);
  if (!botToken) {
    if (cacheKey && lockToken) {
      await store.release(cacheKey, lockToken).catch(() => {});
    }
    logger.error({
      event: 'TELEGRAM_RELAY_BOT_NOT_CONFIGURED',
      bot,
      method,
    });
    return NextResponse.json(
      { ok: false, description: `Bot token for '${bot}' is not configured on relay` },
      { status: 503 }
    );
  }

  // 9. Forward to Telegram Bot API with strict timeout and secret-free logging
  try {
    const upstreamResponse = await fetch(`https://api.telegram.org/bot${botToken}/${method}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(params),
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });

    const responseData = await upstreamResponse.json().catch(() => ({
      ok: false,
      description: 'Invalid JSON response from Telegram API',
    }));

    const durationMs = Date.now() - startedAt;
    const isSuccess = Boolean(upstreamResponse.ok && responseData?.ok);

    if (cacheKey && lockToken) {
      if (isSuccess) {
        await store.complete(cacheKey, lockToken, upstreamResponse.status, responseData).catch((err) => {
          logger.error({
            event: 'TELEGRAM_RELAY_IDEMPOTENCY_COMPLETE_ERROR',
            bot,
            method,
            errorName: err instanceof Error ? err.name : 'UnknownError',
          });
        });
      } else {
        await store.release(cacheKey, lockToken).catch(() => {});
      }
    }

    logger.info({
      event: isSuccess ? 'TELEGRAM_RELAY_SUCCESS' : 'TELEGRAM_RELAY_UPSTREAM_ERROR',
      bot,
      method,
      idempotencyKey: idempotencyKey || undefined,
      httpStatus: upstreamResponse.status,
      ok: isSuccess,
      durationMs,
    });

    return NextResponse.json(responseData, { status: upstreamResponse.status });
  } catch (err: unknown) {
    if (cacheKey && lockToken) {
      await store.release(cacheKey, lockToken).catch(() => {});
    }

    const isTimeout = err instanceof Error && (err.name === 'TimeoutError' || err.name === 'AbortError');
    const durationMs = Date.now() - startedAt;

    logger.error({
      event: 'TELEGRAM_RELAY_NETWORK_ERROR',
      bot,
      method,
      idempotencyKey: idempotencyKey || undefined,
      timeout: isTimeout,
      errorName: err instanceof Error ? err.name : 'UnknownError',
      durationMs,
    });

    return NextResponse.json(
      {
        ok: false,
        description: isTimeout
          ? 'Upstream Telegram API request timed out'
          : 'Network error while forwarding to Telegram API',
      },
      { status: isTimeout ? 504 : 502 }
    );
  }
}
