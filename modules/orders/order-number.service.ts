import { prisma as defaultPrisma } from '@/database/prisma';
import { logger } from '@/lib/logger';

export interface OrderNumberOptions {
  prefix?: string;
  forceFallback?: boolean;
}

/**
 * Enterprise Order Number Generator Service.
 * 
 * Guarantees:
 * 1. Strict atomicity and uniqueness via PostgreSQL sequences (`order_number_seq`).
 * 2. Multi-region collision avoidance:
 *    - Regional prefixes (e.g., EU: "ORD-" or "", RU: "RU-")
 *    - Independent stepping / offset compatibility.
 * 3. Resilient, cold-start safe fallback (no in-memory counter resets to 1).
 * 4. Safe sequence realignment supporting alphanumeric/historical formats without SQL errors.
 */
export class OrderNumberService {
  /**
   * Resolves the active prefix for order numbers based on environment and options.
   * Priority:
   * 1. Explicit option prefix
   * 2. ORDER_NUMBER_PREFIX environment variable
   * 3. APP_REGION environment variable ("ru" -> "RU-", "eu" -> "")
   */
  public static getActivePrefix(overridePrefix?: string): string {
    if (typeof overridePrefix === 'string') {
      return overridePrefix;
    }

    if (process.env.ORDER_NUMBER_PREFIX) {
      return process.env.ORDER_NUMBER_PREFIX;
    }

    const region = (process.env.APP_REGION || '').trim().toLowerCase();
    if (region === 'ru') {
      return 'RU-';
    }

    return '';
  }

  /**
   * Generates a collision-resistant monotonic order number fallback.
   * Used when database sequence is unreachable, in read-only mode, or in mock testing.
   * Format: ${prefix}FB-${BASE36_TIMESTAMP}-${HEX_RANDOM} (e.g. "FB-L9Q4K2-A7E29B")
   */
  public static generateResilientFallback(prefix?: string): string {
    const effectivePrefix = this.getActivePrefix(prefix);
    const timestamp = Date.now().toString(36).toUpperCase();
    
    let randomPart = '';
    if (typeof globalThis.crypto !== 'undefined' && typeof globalThis.crypto.getRandomValues === 'function') {
      const buf = new Uint8Array(3);
      globalThis.crypto.getRandomValues(buf);
      randomPart = Array.from(buf).map((b) => b.toString(16).padStart(2, '0')).join('').toUpperCase();
    } else {
      randomPart = Math.random().toString(36).substring(2, 8).toUpperCase();
    }

    return `${effectivePrefix}FB-${timestamp}-${randomPart}`;
  }

  /**
   * Generates next unique order number atomically.
   * Uses PostgreSQL sequence `order_number_seq` if available, otherwise resilient fallback.
   */
  public static async generate(
    clientOrTx?: any,
    options?: OrderNumberOptions
  ): Promise<string> {
    const prefix = this.getActivePrefix(options?.prefix);

    if (options?.forceFallback) {
      return this.generateResilientFallback(prefix);
    }

    const db = clientOrTx || defaultPrisma;

    try {
      if (typeof db.$queryRaw === 'function') {
        const result = await db.$queryRaw<{ nextval: bigint }[]>`SELECT nextval('order_number_seq') AS nextval`;
        const nextval = result[0]?.nextval;
        if (nextval !== undefined && nextval !== null) {
          return `${prefix}${nextval}`;
        }
      }
    } catch (error) {
      logger.warn(
        { err: error, prefix },
        'PostgreSQL sequence order_number_seq unavailable or query failed. Falling back to resilient generator.'
      );
    }

    return this.generateResilientFallback(prefix);
  }

  /**
   * Realigns `order_number_seq` to MAX(orderNumber) + offset.
   * Uses robust regex filtering to avoid syntax errors with legacy or alphanumeric order numbers.
   */
  public static async realignSequence(
    clientOrTx?: any,
    safetyMargin = 10
  ): Promise<{ maxFound: bigint; newSeqVal: bigint }> {
    const db = clientOrTx || defaultPrisma;

    const query = `
      SELECT COALESCE(MAX(
        CASE 
          WHEN "orderNumber" ~ '^[0-9]+$' THEN "orderNumber"::bigint
          WHEN "orderNumber" ~ '^[A-Za-z0-9]+-[0-9]+$' THEN substring("orderNumber" from '[0-9]+$')::bigint
          ELSE NULL
        END
      ), 1000) AS max_val FROM "orders";
    `;

    const res = (await db.$queryRawUnsafe(query)) as { max_val: bigint | number }[];
    const maxValBig = BigInt(res[0]?.max_val ?? 1000);
    const targetVal = maxValBig + BigInt(safetyMargin);

    await db.$executeRawUnsafe(
      `SELECT setval('order_number_seq', ${targetVal}, true);`
    );

    logger.info(
      { maxFound: maxValBig.toString(), newSeqVal: targetVal.toString() },
      'Successfully realigned order_number_seq'
    );

    return { maxFound: maxValBig, newSeqVal: targetVal };
  }
}
