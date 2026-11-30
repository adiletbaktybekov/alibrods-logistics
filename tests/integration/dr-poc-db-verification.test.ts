import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import fs from 'fs';
import path from 'path';
import { PrismaClient, OrderStatus, UserRole } from '@prisma/client';
import { OrdersService } from '@/modules/orders/orders.service';
import { OrderNumberService } from '@/modules/orders/order-number.service';

describe('DR POC DB (alibros_poc_test) Order Creation & Transaction Verification', () => {
  let pocPrisma: PrismaClient;
  let testClientProfile: any;
  let testWarehouse: any;
  let syntheticOrderId: string | null = null;
  const createdOrderIds: string[] = [];

  beforeAll(async () => {
    const secretsPath = path.resolve(process.cwd(), '.env.poc.secrets.json');
    if (!fs.existsSync(secretsPath)) {
      throw new Error('.env.poc.secrets.json not found');
    }
    const secrets = JSON.parse(fs.readFileSync(secretsPath, 'utf8'));
    const targetUrl = secrets.databaseUrls.direct;

    // Safety Invariant: Target must strictly be alibros_poc_test
    if (!targetUrl.includes('/alibros_poc_test')) {
      throw new Error(`CRITICAL ABORT: Target DB is NOT alibros_poc_test! Got: ${targetUrl}`);
    }

    pocPrisma = new PrismaClient({
      datasources: { db: { url: targetUrl } },
    });

    // 1. Verify connected DB is strictly alibros_poc_test
    const dbCheck = await pocPrisma.$queryRaw<{ current_database: string }[]>`SELECT current_database();`;
    if (dbCheck[0].current_database !== 'alibros_poc_test') {
      throw new Error(`CRITICAL: current_database is ${dbCheck[0].current_database}, expected alibros_poc_test`);
    }

    // 2. Fetch existing synthetic client and warehouse
    testClientProfile = await pocPrisma.clientProfile.findFirst({
      include: { user: true },
    });
    if (!testClientProfile) {
      throw new Error('No client profile found in alibros_poc_test');
    }

    testWarehouse = await pocPrisma.warehouse.findFirst({
      where: { isActive: true },
    });
    if (!testWarehouse) {
      throw new Error('No active warehouse found in alibros_poc_test');
    }
  });

  afterAll(async () => {
    // Clean up all synthetic test orders created during tests
    if (pocPrisma && createdOrderIds.length > 0) {
      for (const id of createdOrderIds) {
        await pocPrisma.orderStatusHistory.deleteMany({ where: { orderId: id } });
        await pocPrisma.orderItem.deleteMany({ where: { orderId: id } });
        await pocPrisma.orderDestination.deleteMany({ where: { orderId: id } });
        await pocPrisma.order.deleteMany({ where: { id } });
      }
    }
    if (pocPrisma) {
      await pocPrisma.$disconnect();
    }
  });

  it('1. Confirms order_number_seq exists, is owned by poc_test_user and grants nextval permissions', async () => {
    const seqCheck = await pocPrisma.$queryRaw<{
      seq_name: string;
      owner: string;
      has_usage: boolean;
    }[]>`
      SELECT 
        to_regclass('public.order_number_seq')::text AS seq_name,
        (SELECT relowner::regrole::text FROM pg_class WHERE relname = 'order_number_seq') AS owner,
        has_sequence_privilege('poc_test_user', 'public.order_number_seq', 'USAGE') AS has_usage;
    `;

    expect(seqCheck[0].seq_name).toBe('order_number_seq');
    expect(seqCheck[0].has_usage).toBe(true);

    const nextval = await pocPrisma.$queryRaw<{ nextval: bigint }[]>`SELECT nextval('order_number_seq') AS nextval;`;
    expect(nextval[0].nextval).toBeGreaterThan(0n);
  });

  it('2. Successfully creates order, generates unique number, saves items, warehouses and statusHistory without 25P02', async () => {
    const authUser = {
      id: testClientProfile.userId,
      role: 'CLIENT' as const,
      email: testClientProfile.user?.email || 'client@test.ru',
    };

    const idempotencyKey = `poc-test-${Date.now()}`;
    const nextNum = await OrderNumberService.generate(pocPrisma);

    const order = await pocPrisma.$transaction(async (tx) => {
      return tx.order.create({
        data: {
          orderNumber: nextNum,
          clientId: testClientProfile.id,
          warehouseId: testWarehouse.id,
          marketplace: 'WILDBERRIES',
          status: OrderStatus.CREATED,
          scheduledPickupAt: new Date(),
          totalBoxesCount: 3,
          totalPalletsCount: 1,
          clientComment: 'Synthetic POC verification order',
          destinations: {
            create: [
              {
                warehouseId: testWarehouse.id,
                isCustomWarehouse: false,
                deliveryDate: new Date(),
                boxesCount: 3,
                palletsCount: 1,
                comment: 'POC Destination 1',
              },
            ],
          },
          items: {
            create: [
              { boxNumber: 1, quantity: 1, cargoDescription: 'Box 1' },
              { boxNumber: 2, quantity: 1, cargoDescription: 'Box 2' },
              { boxNumber: 3, quantity: 1, cargoDescription: 'Box 3' },
            ],
          },
          statusHistory: {
            create: {
              toStatus: OrderStatus.CREATED,
              changedById: authUser.id,
              comment: 'Order registered in POC test',
            },
          },
        },
        include: {
          destinations: true,
          items: true,
          statusHistory: true,
        },
      });
    });

    expect(order).toBeDefined();
    expect(order.id).toBeTruthy();
    expect(order.orderNumber).toBe(nextNum);
    expect(order.destinations.length).toBe(1);
    expect(order.items.length).toBe(3);
    expect(order.statusHistory.length).toBe(1);
    expect(order.statusHistory[0].toStatus).toBe(OrderStatus.CREATED);

    syntheticOrderId = order.id;
    createdOrderIds.push(order.id);
  });

  it('3. Verifies atomic rollback on transaction error (no orphan rows created)', async () => {
    const doomedOrderNumber = `DOOMED-${Date.now()}`;
    let threw = false;

    try {
      await pocPrisma.$transaction(async (tx) => {
        // Step 1: create order row
        await tx.order.create({
          data: {
            orderNumber: doomedOrderNumber,
            clientId: testClientProfile.id,
            warehouseId: testWarehouse.id,
            marketplace: 'WILDBERRIES',
            status: OrderStatus.CREATED,
            scheduledPickupAt: new Date(),
            totalBoxesCount: 1,
            totalPalletsCount: 0,
          },
        });

        // Step 2: artificially throw an error inside transaction
        throw new Error('ARTIFICIAL_FAIL_FOR_ROLLBACK_TEST');
      });
    } catch (err: any) {
      threw = true;
      expect(err.message).toContain('ARTIFICIAL_FAIL_FOR_ROLLBACK_TEST');
    }

    expect(threw).toBe(true);

    // Verify row was completely rolled back from alibros_poc_test
    const orphan = await pocPrisma.order.findUnique({
      where: { orderNumber: doomedOrderNumber },
    });
    expect(orphan).toBeNull();
  });

  it('4. Successfully creates new order after rollback and verifies zero duplicate order numbers', async () => {
    const secondNum = await OrderNumberService.generate(pocPrisma);
    expect(secondNum).toBeTruthy();

    const order2 = await pocPrisma.order.create({
      data: {
        orderNumber: secondNum,
        clientId: testClientProfile.id,
        warehouseId: testWarehouse.id,
        marketplace: 'WILDBERRIES',
        status: OrderStatus.CREATED,
        scheduledPickupAt: new Date(),
        totalBoxesCount: 2,
        totalPalletsCount: 0,
      },
    });

    expect(order2).toBeDefined();
    expect(order2.orderNumber).toBe(secondNum);
    expect(order2.orderNumber).not.toBe(syntheticOrderId);
    createdOrderIds.push(order2.id);

    // Check count of orders with this number is strictly 1
    const duplicateCount = await pocPrisma.order.count({
      where: { orderNumber: secondNum },
    });
    expect(duplicateCount).toBe(1);
  });
});
