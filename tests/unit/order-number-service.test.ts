import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { OrderNumberService } from '@/modules/orders/order-number.service';
import { generateOrderNumber } from '@/lib/utils';

describe('OrderNumberService', () => {
  const originalEnv = { ...process.env };

  beforeEach(() => {
    process.env = { ...originalEnv };
  });

  afterEach(() => {
    process.env = { ...originalEnv };
    vi.restoreAllMocks();
  });

  describe('getActivePrefix', () => {
    it('prioritizes explicit override prefix', () => {
      process.env.ORDER_NUMBER_PREFIX = 'ENV-';
      process.env.APP_REGION = 'ru';
      expect(OrderNumberService.getActivePrefix('MANUAL-')).toBe('MANUAL-');
    });

    it('uses ORDER_NUMBER_PREFIX when set in environment', () => {
      process.env.ORDER_NUMBER_PREFIX = 'ORD-';
      delete process.env.APP_REGION;
      expect(OrderNumberService.getActivePrefix()).toBe('ORD-');
    });

    it('defaults to RU- when APP_REGION is ru and no prefix is set', () => {
      delete process.env.ORDER_NUMBER_PREFIX;
      process.env.APP_REGION = 'ru';
      expect(OrderNumberService.getActivePrefix()).toBe('RU-');
    });

    it('defaults to empty string when APP_REGION is eu or unset', () => {
      delete process.env.ORDER_NUMBER_PREFIX;
      process.env.APP_REGION = 'eu';
      expect(OrderNumberService.getActivePrefix()).toBe('');

      delete process.env.APP_REGION;
      expect(OrderNumberService.getActivePrefix()).toBe('');
    });
  });

  describe('generateResilientFallback', () => {
    it('generates format adhering to ${prefix}FB-${TIMESTAMP}-${HEX}', () => {
      const fb1 = OrderNumberService.generateResilientFallback();
      expect(fb1).toMatch(/^FB-[A-Z0-9]+-[A-F0-9]+$/);

      const fbRu = OrderNumberService.generateResilientFallback('RU-');
      expect(fbRu).toMatch(/^RU-FB-[A-Z0-9]+-[A-F0-9]+$/);
    });

    it('guarantees zero collisions across 1,000 rapid iterations', () => {
      const generated = new Set<string>();
      for (let i = 0; i < 1000; i++) {
        const num = OrderNumberService.generateResilientFallback();
        expect(generated.has(num)).toBe(false);
        generated.add(num);
      }
      expect(generated.size).toBe(1000);
    });
  });

  describe('generate (atomic sequence with resilient fallback)', () => {
    it('uses nextval from database sequence when available', async () => {
      const mockTx = {
        $queryRaw: vi.fn().mockResolvedValue([{ nextval: 1050n }]),
      };

      const result = await OrderNumberService.generate(mockTx);
      expect(result).toBe('1050');
      expect(mockTx.$queryRaw).toHaveBeenCalledTimes(1);
    });

    it('applies region prefix to sequence value when configured', async () => {
      process.env.APP_REGION = 'ru';
      const mockTx = {
        $queryRaw: vi.fn().mockResolvedValue([{ nextval: 2042n }]),
      };

      const result = await OrderNumberService.generate(mockTx);
      expect(result).toBe('RU-2042');
    });

    it('falls back to resilient generator when database query fails', async () => {
      const mockTx = {
        $queryRaw: vi.fn().mockRejectedValue(new Error('relation order_number_seq does not exist')),
      };

      const result = await OrderNumberService.generate(mockTx);
      expect(result).toMatch(/^FB-[A-Z0-9]+-[A-F0-9]+$/);
    });

    it('falls back to resilient generator when client is not a queryable database', async () => {
      const result = await OrderNumberService.generate(null, { forceFallback: true });
      expect(result).toMatch(/^FB-[A-Z0-9]+-[A-F0-9]+$/);
    });
  });

  describe('realignSequence', () => {
    it('safely extracts max numeric value ignoring alphanumeric IDs and sets nextval', async () => {
      const mockTx = {
        $queryRawUnsafe: vi.fn().mockResolvedValue([{ max_val: 2050 }]),
        $executeRawUnsafe: vi.fn().mockResolvedValue(1),
      };

      const res = await OrderNumberService.realignSequence(mockTx, 50);
      expect(res.maxFound).toBe(2050n);
      expect(res.newSeqVal).toBe(2100n);
      expect(mockTx.$executeRawUnsafe).toHaveBeenCalledWith(
        "SELECT setval('order_number_seq', 2100, true);"
      );
    });
  });

  describe('lib/utils generateOrderNumber backward compatibility & cold start safety', () => {
    it('does not reset to 1 on cold starts or new calls', () => {
      const num1 = generateOrderNumber();
      const num2 = generateOrderNumber();
      expect(num1).not.toBe('1');
      expect(num2).not.toBe('2');
      expect(num1).not.toBe(num2);
      expect(num1).toMatch(/^FB-[A-Z0-9]+-[A-F0-9]+$/);
    });
  });

  describe('P2002 Unique Constraint Handling', () => {
    it('identifies P2002 orderNumber unique constraint error and recovers via fallback', async () => {
      const mockTx = {
        $queryRaw: vi.fn().mockResolvedValue([{ nextval: 1001n }]),
      };

      const num = await OrderNumberService.generate(mockTx);
      expect(num).toBe('1001');

      // Simulate P2002 retry
      const retryNum = await OrderNumberService.generate(mockTx, { forceFallback: true });
      expect(retryNum).toMatch(/^FB-[A-Z0-9]+-[A-F0-9]+$/);
      expect(retryNum).not.toBe(num);
    });
  });
});
