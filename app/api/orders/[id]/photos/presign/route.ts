import { NextRequest, NextResponse } from 'next/server';
import { prisma } from '@/database/prisma';
import { getCurrentUser } from '@/app/actions/auth';
import { getFileStorageProvider } from '@/modules/storage/storage.service';
import { FencingService } from '@/modules/dr/fencing.service';
import { UserRole } from '@prisma/client';
import crypto from 'node:crypto';

export const dynamic = 'force-dynamic';

const ALLOWED_MIME_TYPES = new Set([
  'image/jpeg',
  'image/png',
  'image/webp',
  'image/heic',
  'image/heif',
  'application/pdf',
]);

const MAX_FILE_SIZE_BYTES = 20 * 1024 * 1024; // 20 MB direct-to-S3 limit (bypasses 3.5 MB API Gateway limit)

/**
 * Generates a pre-signed S3/R2/Yandex-Object-Storage PUT URL for direct file upload.
 * Solves Yandex API Gateway's 3.5 MB body limit for large mobile photos.
 * Strictly guarded by FencingService, RBAC, and IDOR checks.
 */
export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> }
) {
  if (FencingService.isFenced()) {
    return NextResponse.json(
      { error: 'PRIMARY_FENCED', message: 'Uploads are suspended while node is fenced' },
      { status: 503 }
    );
  }

  const user = await getCurrentUser();
  if (!user) {
    return NextResponse.json({ error: 'Необходима авторизация' }, { status: 401 });
  }

  const { id: orderId } = await params;

  let body: { mimeType?: string; sizeBytes?: number; photoType?: string };
  try {
    body = (await request.json()) as { mimeType?: string; sizeBytes?: number; photoType?: string };
  } catch {
    return NextResponse.json({ error: 'Некорректный JSON' }, { status: 400 });
  }

  const mimeType = (body.mimeType || '').trim().toLowerCase();
  if (!ALLOWED_MIME_TYPES.has(mimeType)) {
    return NextResponse.json({ error: 'Неподдерживаемый формат файла' }, { status: 400 });
  }

  if (typeof body.sizeBytes === 'number' && (body.sizeBytes <= 0 || body.sizeBytes > MAX_FILE_SIZE_BYTES)) {
    return NextResponse.json(
      { error: `Размер файла должен быть от 1 байта до ${MAX_FILE_SIZE_BYTES / (1024 * 1024)} МБ` },
      { status: 400 }
    );
  }

  const order = await prisma.order.findUnique({
    where: { id: orderId },
    include: {
      client: true,
      assignments: { include: { driver: true } },
    },
  });

  if (!order) {
    return NextResponse.json({ error: 'Заявка не найдена' }, { status: 404 });
  }

  const staffRoles: UserRole[] = [
    UserRole.SUPER_ADMIN,
    UserRole.ADMIN,
    UserRole.MANAGER,
  ];
  const isStaff = staffRoles.includes(user.role);
  const isAssignedDriver =
    user.role === UserRole.DRIVER &&
    order.assignments.some((a) => a.driver?.userId === user.id);
  const isOwnerClient =
    user.role === UserRole.CLIENT && order.client?.userId === user.id;

  if (!isStaff && !isAssignedDriver && !isOwnerClient) {
    return NextResponse.json({ error: 'Доступ запрещён' }, { status: 403 });
  }

  const storage = getFileStorageProvider();
  if (!storage.isConfigured()) {
    return NextResponse.json(
      { error: 'S3-хранилище не настроено на этом узле' },
      { status: 503 }
    );
  }

  const ext = mimeType.split('/')[1]?.replace(/[^a-z0-9]/g, '') || 'jpg';
  const fileKey = `orders/${order.id}/${Date.now()}-${crypto.randomBytes(6).toString('hex')}.${ext}`;
  const uploadUrl = await storage.getSignedUploadUrl(fileKey, mimeType, 300);

  if (!uploadUrl) {
    return NextResponse.json(
      { error: 'Не удалось сформировать ссылку для загрузки файла' },
      { status: 500 }
    );
  }

  return NextResponse.json({
    uploadUrl,
    fileKey,
    expiresInSeconds: 300,
    maxSizeBytes: MAX_FILE_SIZE_BYTES,
  });
}
