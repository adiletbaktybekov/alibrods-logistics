import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import fs from 'fs';
import path from 'path';
import { PrismaClient, OrderStatus, UserRole } from '@prisma/client';

describe('DR POC Full Lifecycle Verification (alibros_poc_test)', () => {
  let pocPrisma: PrismaClient;
  let AuthService: typeof import('@/modules/auth/auth.service').AuthService;
  let ClientsService: typeof import('@/modules/clients/clients.service').ClientsService;
  let OrdersService: typeof import('@/modules/orders/orders.service').OrdersService;

  let testWarehouse: { id: string; name: string; marketplace: string };
  let registeredUserId: string | null = null;
  let registeredClientProfileId: string | null = null;
  const createdOrderIds: string[] = [];
  const createdIdempotencyKeys: string[] = [];

  const uniqueSuffix = `${Date.now().toString().slice(-6)}`;
  const syntheticPhone = `+7901${uniqueSuffix}1`.slice(0, 12); // +7901XXXXXX1 -> valid 11-digit RU E.164
  const syntheticCompany = `POC-E2E-Company-${uniqueSuffix}`;
  const syntheticPassword = `PocE2e_${uniqueSuffix}!9xZ`;

  beforeAll(async () => {
    const secretsPath = path.resolve(process.cwd(), '.env.poc.secrets.json');
    if (!fs.existsSync(secretsPath)) {
      throw new Error('.env.poc.secrets.json not found');
    }
    const secrets = JSON.parse(fs.readFileSync(secretsPath, 'utf8'));
    const targetUrl: string = secrets.databaseUrls.direct;

    // Strict safety invariant: ONLY alibros_poc_test
    if (!targetUrl.includes('/alibros_poc_test')) {
      throw new Error('CRITICAL ABORT: Target DB is NOT alibros_poc_test!');
    }

    // Bind app env to isolated POC test database BEFORE importing app services
    process.env.DATABASE_URL = targetUrl;
    process.env.DIRECT_URL = targetUrl;
    process.env.JWT_SECRET = secrets.jwtSecret;
    process.env.TELEGRAM_ENABLE_GROUP_NOTIFICATIONS = 'false';
    process.env.DR_FENCING_MODE = 'ACTIVE';

    // Reset global prisma singleton if cached from another test
    const g = globalThis as unknown as { prisma?: PrismaClient };
    if (g.prisma) {
      await g.prisma.$disconnect().catch(() => {});
      g.prisma = undefined;
    }

    const prismaModule = await import('@/database/prisma');
    pocPrisma = prismaModule.prisma;

    const dbCheck = await pocPrisma.$queryRaw<{ current_database: string }[]>`SELECT current_database();`;
    if (dbCheck[0].current_database !== 'alibros_poc_test') {
      throw new Error(`CRITICAL ABORT: Connected to ${dbCheck[0].current_database}, expected alibros_poc_test`);
    }

    AuthService = (await import('@/modules/auth/auth.service')).AuthService;
    ClientsService = (await import('@/modules/clients/clients.service')).ClientsService;
    OrdersService = (await import('@/modules/orders/orders.service')).OrdersService;

    const wh = await pocPrisma.warehouse.findFirst({ where: { isActive: true } });
    if (!wh) throw new Error('No active warehouse found in alibros_poc_test');
    testWarehouse = wh;
  });

  afterAll(async () => {
    if (!pocPrisma) return;
    // Delete ONLY records created for this synthetic test client by exact IDs
    const clientOrderIds = registeredClientProfileId
      ? (await pocPrisma.order.findMany({ where: { clientId: registeredClientProfileId }, select: { id: true } })).map((o) => o.id)
      : [];
    const allOrderIds = Array.from(new Set([...createdOrderIds, ...clientOrderIds]));
    for (const orderId of allOrderIds) {
      await pocPrisma.orderStatusHistory.deleteMany({ where: { orderId } });
      await pocPrisma.orderItem.deleteMany({ where: { orderId } });
      await pocPrisma.orderDestination.deleteMany({ where: { orderId } });
      await pocPrisma.order.deleteMany({ where: { id: orderId } });
    }
    if (createdIdempotencyKeys.length > 0) {
      await pocPrisma.idempotencyKey.deleteMany({ where: { key: { in: createdIdempotencyKeys } } });
    }
    if (registeredUserId) {
      await pocPrisma.idempotencyKey.deleteMany({ where: { userId: registeredUserId } });
      await pocPrisma.auditLog.deleteMany({ where: { userId: registeredUserId } });
    }
    if (registeredClientProfileId) {
      await pocPrisma.clientProfile.deleteMany({ where: { id: registeredClientProfileId } });
    }
    if (registeredUserId) {
      await pocPrisma.user.deleteMany({ where: { id: registeredUserId } });
    }
    await pocPrisma.$disconnect();
  }, 30000);

  it('1-2. Registers synthetic client with atomic User + ClientProfile + CLIENT role', async () => {
    const reg = await AuthService.registerClient({
      companyName: syntheticCompany,
      contactPerson: 'POC E2E Тестов',
      warehouseAddress: 'Москва, ул. Тестовая, д. 1',
      phone: syntheticPhone,
      password: syntheticPassword,
    });

    expect(reg.token).toBeTruthy();
    expect(reg.user.role).toBe(UserRole.CLIENT);
    expect(reg.user.isActive).toBe(true);
    expect(reg.user.phone).toBe(syntheticPhone);
    expect(reg.user.clientProfile).toBeTruthy();
    expect(reg.user.clientProfile?.companyName).toBe(syntheticCompany);

    registeredUserId = reg.user.id;
    registeredClientProfileId = reg.user.clientProfile!.id;

    // Duplicate registration must fail with ConflictError (not raw P2002)
    await expect(
      AuthService.registerClient({
        companyName: syntheticCompany,
        contactPerson: 'Duplicate',
        warehouseAddress: 'Москва',
        phone: syntheticPhone,
        password: syntheticPassword,
      })
    ).rejects.toThrow(/уже зарегистрирован/i);
  });

  it('3. Displays client in POC admin list and finds by formatted phone search', async () => {
    const listAll = await ClientsService.listWithPagination({ page: 1, pageSize: 25 });
    expect(listAll.items.some((c) => c.id === registeredClientProfileId)).toBe(true);

    // Search with spaces/dashes and leading 8 (Russian local format)
    const localRuFormat = `8 (${syntheticPhone.slice(2, 5)}) ${syntheticPhone.slice(5, 8)}-${syntheticPhone.slice(8)}`;
    const byFormattedPhone = await ClientsService.listWithPagination({ search: localRuFormat });
    expect(byFormattedPhone.items.some((c) => c.id === registeredClientProfileId)).toBe(true);

    // Client detail card loads properly
    const detail = await ClientsService.getById(registeredClientProfileId!);
    expect(detail.companyName).toBe(syntheticCompany);
    expect(detail.user.phone).toBe(syntheticPhone);
  });

  it('4. Authenticates newly registered client via AuthService.login', async () => {
    const loginRes = await AuthService.login({
      login: syntheticPhone,
      password: syntheticPassword,
    });
    expect(loginRes.token).toBeTruthy();
    expect(loginRes.user.id).toBe(registeredUserId);
    expect(loginRes.user.role).toBe(UserRole.CLIENT);
  });

  it('5-9. Creates order with idempotency, verifies all PG relations & admin visibility, replays without duplicates', async () => {
    const authUser = {
      id: registeredUserId!,
      role: UserRole.CLIENT,
      phone: syntheticPhone,
      email: null,
    };

    const idempotencyKey = `POC-E2E-IK-${uniqueSuffix}`;
    createdIdempotencyKeys.push(idempotencyKey);

    const deliveryDate = new Date(Date.now() + 24 * 60 * 60 * 1000);
    const dto = {
      destinations: [
        {
          warehouseId: testWarehouse.id,
          isCustomWarehouse: false,
          deliveryDate,
          boxesCount: 3,
          palletsCount: 1,
          comment: 'POC-E2E Destination',
        },
      ],
      totalBoxesCount: 3,
      totalPalletsCount: 1,
      clientComment: `POC-E2E-Order-${uniqueSuffix}`,
      idempotencyKey,
    };

    const order = await OrdersService.createFromClient(authUser, dto);
    expect(order.id).toBeTruthy();
    expect(order.orderNumber).toBeTruthy();
    expect(order.status).toBe(OrderStatus.CREATED);
    createdOrderIds.push(order.id);

    // Verify all related rows in PostgreSQL
    const dbOrder = await pocPrisma.order.findUnique({
      where: { id: order.id },
      include: { destinations: true, items: true, statusHistory: true, client: true },
    });
    expect(dbOrder).not.toBeNull();
    expect(dbOrder!.clientId).toBe(registeredClientProfileId);
    expect(dbOrder!.destinations.length).toBe(1);
    expect(dbOrder!.items.length).toBe(3);
    expect(dbOrder!.statusHistory.length).toBe(1);
    expect(dbOrder!.statusHistory[0].toStatus).toBe(OrderStatus.CREATED);

    // Replay with the EXACT same idempotencyKey -> must return same order, zero duplicates
    const replay = await OrdersService.createFromClient(authUser, dto);
    expect(replay.id).toBe(order.id);
    expect(replay.orderNumber).toBe(order.orderNumber);

    const sameClientOrdersCount = await pocPrisma.order.count({
      where: { clientId: registeredClientProfileId! },
    });
    expect(sameClientOrdersCount).toBe(1);
  }, 30000);

  it('10-11. Verifies atomic rollback on artificial tx error and clean retry afterwards', async () => {
    const doomedNum = `POC-E2E-DOOMED-${uniqueSuffix}`;
    await expect(
      pocPrisma.$transaction(async (tx) => {
        await tx.order.create({
          data: {
            orderNumber: doomedNum,
            clientId: registeredClientProfileId!,
            warehouseId: testWarehouse.id,
            marketplace: 'WILDBERRIES',
            status: OrderStatus.CREATED,
            scheduledPickupAt: new Date(),
            totalBoxesCount: 1,
            totalPalletsCount: 0,
          },
        });
        throw new Error('ARTIFICIAL_TX_FAILURE');
      })
    ).rejects.toThrow('ARTIFICIAL_TX_FAILURE');

    const orphan = await pocPrisma.order.findUnique({ where: { orderNumber: doomedNum } });
    expect(orphan).toBeNull();

    // Subsequent real order creation succeeds cleanly without 25P02
    const authUser = {
      id: registeredUserId!,
      role: UserRole.CLIENT,
      phone: syntheticPhone,
      email: null,
    };
    const afterRollback = await OrdersService.createFromClient(authUser, {
      destinations: [
        {
          warehouseId: testWarehouse.id,
          isCustomWarehouse: false,
          deliveryDate: new Date(Date.now() + 48 * 60 * 60 * 1000),
          boxesCount: 2,
          palletsCount: 0,
        },
      ],
      totalBoxesCount: 2,
      totalPalletsCount: 0,
      clientComment: `POC-E2E-AfterRollback-${uniqueSuffix}`,
    });
    expect(afterRollback.id).toBeTruthy();
    createdOrderIds.push(afterRollback.id);
  }, 30000);

  it('12. Handles 5 parallel order creation requests without 25P02 or orderNumber collisions', async () => {
    const authUser = {
      id: registeredUserId!,
      role: UserRole.CLIENT,
      phone: syntheticPhone,
      email: null,
    };

    const promises = Array.from({ length: 5 }, (_, idx) => {
      const ik = `POC-E2E-PAR-${uniqueSuffix}-${idx}`;
      createdIdempotencyKeys.push(ik);
      return OrdersService.createFromClient(authUser, {
        destinations: [
          {
            warehouseId: testWarehouse.id,
            isCustomWarehouse: false,
            deliveryDate: new Date(Date.now() + 72 * 60 * 60 * 1000),
            boxesCount: 1,
            palletsCount: 0,
          },
        ],
        totalBoxesCount: 1,
        totalPalletsCount: 0,
        clientComment: `POC-E2E-Parallel-${idx}`,
        idempotencyKey: ik,
      });
    });

    const orders = await Promise.all(promises);
    const numbers = new Set(orders.map((o) => o.orderNumber));
    for (const o of orders) {
      createdOrderIds.push(o.id);
    }

    expect(orders.length).toBe(5);
    expect(numbers.size).toBe(5); // 5 strictly unique order numbers
  }, 30000);
});
