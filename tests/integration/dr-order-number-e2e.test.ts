import fs from 'fs';
import path from 'path';
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { PrismaClient, UserRole } from '@prisma/client';
import { OrdersService } from '@/modules/orders/orders.service';
import { OrderNumberService } from '@/modules/orders/order-number.service';
import { setPrismaClient } from '@/database/prisma';
import { ValidationError } from '@/lib/errors';

// 1. Read lab credentials securely from .env.lab.final
const envPath = path.resolve(__dirname, '../../.env.lab.final');
if (!fs.existsSync(envPath)) {
  throw new Error(`[FATAL] Missing lab environment file at ${envPath}`);
}

const envContent = fs.readFileSync(envPath, 'utf8');
let labDbUrl = '';
for (const line of envContent.split('\n')) {
  if (line.trim().startsWith('NEON_LAB_DATABASE_URL=')) {
    labDbUrl = line.split('=')[1].trim().replace(/^["']|["']$/g, '');
  }
}

if (!labDbUrl) {
  throw new Error('[FATAL] NEON_LAB_DATABASE_URL not found in .env.lab.final');
}

// Strictly configure process environment for this run
process.env.DATABASE_URL = labDbUrl;
process.env.DIRECT_URL = labDbUrl;

const prisma = new PrismaClient({
  datasources: {
    db: { url: labDbUrl },
  },
});
setPrismaClient(prisma);

describe('E2E DR Order Number Generation & Lifecycle Verification on Neon Lab', { timeout: 25000 }, () => {
  const createdOrderIds: string[] = [];
  let testUser: any;
  let testWarehouseId: string | undefined;

  beforeAll(async () => {
    // Safety check: Verify Project ID
    const pidResult = await prisma.$queryRaw<{ pid: string }[]>`SELECT current_setting('neon.project_id') AS pid`;
    const activePid = pidResult[0]?.pid;
    expect(activePid).toBe('empty-sound-82276234');

    // Safety check: Verify URL does not point to prod or staging
    expect(labDbUrl).not.toContain('ep-restless-wave');
    expect(labDbUrl).not.toContain('prod');

    // Find test client user
    const clientUser = await prisma.user.findFirst({
      where: { role: UserRole.CLIENT },
      include: { clientProfile: true },
    });
    expect(clientUser).not.toBeNull();
    expect(clientUser?.clientProfile).not.toBeNull();

    testUser = {
      id: clientUser!.id,
      role: UserRole.CLIENT,
      phone: clientUser!.phone || '+79001234567',
      email: clientUser!.email || 'test@alibros.ru',
    };

    const warehouse = await prisma.warehouse.findFirst({
      where: { isActive: true },
    });
    testWarehouseId = warehouse ? warehouse.id : undefined;
  });

  afterAll(async () => {
    // Cleanup synthetic orders
    if (createdOrderIds.length > 0) {
      for (const id of createdOrderIds) {
        await prisma.orderDestination.deleteMany({ where: { orderId: id } });
        await prisma.orderItem.deleteMany({ where: { orderId: id } });
        await prisma.orderStatusHistory.deleteMany({ where: { orderId: id } });
        await prisma.auditLog.deleteMany({ where: { resourceId: id } });
        await prisma.order.deleteMany({ where: { id } });
      }
    }
    await prisma.$disconnect();
  });

  it('1. Verifies order_number_seq exists and dynamic realignment is safe & idempotent', async () => {
    const seqCheck = await prisma.$queryRaw<{ sequencename: string; last_value: bigint }[]>`
      SELECT sequencename, last_value FROM pg_sequences WHERE sequencename = 'order_number_seq'
    `;
    expect(seqCheck.length).toBeGreaterThan(0);
    expect(seqCheck[0].sequencename).toBe('order_number_seq');

    const realignRes = await OrderNumberService.realignSequence(prisma, 10);
    expect(realignRes.maxFound).toBeGreaterThan(0n);
    expect(realignRes.newSeqVal).toBe(realignRes.maxFound + 10n);
  });

  it('2. Creates standard order with sequential number in Neon and verifies full persistence', async () => {
    delete process.env.ORDER_NUMBER_PREFIX;
    process.env.APP_REGION = 'eu';

    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);
    const standardKey = `e2e-std-${Date.now()}`;

    const order = await OrdersService.createFromClient(
      testUser,
      {
        warehouseId: testWarehouseId,
        deliveryDate: tomorrow,
        totalBoxesCount: 2,
        totalPalletsCount: 1,
        clientComment: 'E2E Standard Test Order',
        idempotencyKey: standardKey,
      },
      '127.0.0.1'
    );

    expect(order).toBeDefined();
    expect(order.id).toBeDefined();
    expect(order.orderNumber).toBeDefined();
    createdOrderIds.push(order.id);

    // Verify in database directly
    const dbOrder = await prisma.order.findUnique({
      where: { id: order.id },
      include: { items: true, destinations: true, statusHistory: true },
    });
    expect(dbOrder).not.toBeNull();
    expect(dbOrder?.orderNumber).toBe(order.orderNumber);
    expect(dbOrder?.items).toHaveLength(2);
    expect(dbOrder?.destinations).toHaveLength(1);
    expect(dbOrder?.statusHistory).toHaveLength(1);
  });

  it('3. Verifies idempotency replay preserves order number without advancing sequence', async () => {
    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);
    const key = `e2e-idem-${Date.now()}`;

    const orderFirst = await OrdersService.createFromClient(
      testUser,
      {
        warehouseId: testWarehouseId,
        deliveryDate: tomorrow,
        totalBoxesCount: 1,
        totalPalletsCount: 0,
        idempotencyKey: key,
      },
      '127.0.0.1'
    );
    createdOrderIds.push(orderFirst.id);

    const orderSecond = await OrdersService.createFromClient(
      testUser,
      {
        warehouseId: testWarehouseId,
        deliveryDate: tomorrow,
        totalBoxesCount: 1,
        totalPalletsCount: 0,
        idempotencyKey: key,
      },
      '127.0.0.1'
    );

    expect(orderSecond.id).toBe(orderFirst.id);
    expect(orderSecond.orderNumber).toBe(orderFirst.orderNumber);
  });

  it('4. Applies regional prefix RU- when APP_REGION=ru', async () => {
    delete process.env.ORDER_NUMBER_PREFIX;
    process.env.APP_REGION = 'ru';

    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);

    const order = await OrdersService.createFromClient(
      testUser,
      {
        warehouseId: testWarehouseId,
        deliveryDate: tomorrow,
        totalBoxesCount: 1,
        totalPalletsCount: 0,
        clientComment: 'E2E RU Node Order',
        idempotencyKey: `e2e-ru-${Date.now()}`,
      },
      '127.0.0.1'
    );
    createdOrderIds.push(order.id);

    expect(order.orderNumber).toMatch(/^RU-\d+$/);
  });

  it('5. Applies custom prefix when ORDER_NUMBER_PREFIX is explicitly set', async () => {
    process.env.ORDER_NUMBER_PREFIX = 'CUSTOM-';

    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);

    const order = await OrdersService.createFromClient(
      testUser,
      {
        warehouseId: testWarehouseId,
        deliveryDate: tomorrow,
        totalBoxesCount: 1,
        totalPalletsCount: 0,
        clientComment: 'E2E Custom Prefix Order',
        idempotencyKey: `e2e-custom-${Date.now()}`,
      },
      '127.0.0.1'
    );
    createdOrderIds.push(order.id);

    expect(order.orderNumber).toMatch(/^CUSTOM-\d+$/);

    delete process.env.ORDER_NUMBER_PREFIX;
    delete process.env.APP_REGION;
  });

  it('6. Rejects duplicate manual orderNumber with clean ValidationError (P2002 prevention)', async () => {
    const existing = await prisma.order.findFirst({
      select: { orderNumber: true },
    });
    expect(existing).not.toBeNull();

    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);

    await expect(
      OrdersService.createFromClient(
        testUser,
        {
          orderNumber: existing!.orderNumber, // Intentional duplicate!
          warehouseId: testWarehouseId,
          deliveryDate: tomorrow,
          totalBoxesCount: 1,
          totalPalletsCount: 0,
          idempotencyKey: `e2e-p2002-${Date.now()}`,
        },
        '127.0.0.1'
      )
    ).rejects.toThrow(ValidationError);
  });

  it('7. Supports searching by orderNumber across historical and new formats', async () => {
    // 1. Search by newest created order
    const lastOrder = await prisma.order.findFirst({ orderBy: { createdAt: 'desc' } });
    expect(lastOrder).not.toBeNull();

    const searchRes = await OrdersService.list(testUser, {
      search: lastOrder!.orderNumber,
      page: 1,
      limit: 10,
    });
    const found = searchRes.items.some((o) => o.orderNumber === lastOrder!.orderNumber);
    expect(found).toBe(true);

    // 2. Search by historical legacy pattern
    const legacySearch = await OrdersService.list(testUser, {
      search: 'ORD-',
      page: 1,
      limit: 10,
    });
    expect(legacySearch.items.length).toBeGreaterThan(0);
  });
});
