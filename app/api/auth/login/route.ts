import { NextRequest, NextResponse } from 'next/server';
import { cookies } from 'next/headers';
import { AuthService } from '@/modules/auth/auth.service';
import { loginSchema } from '@/modules/auth/auth.dto';
import { isTransientConnectionError } from '@/database/prisma-retry';
import { UnauthorizedError, ValidationError } from '@/lib/errors';

export const dynamic = 'force-dynamic';

const COOKIE_NAME = 'alibros_token';
const STAFF_ROLES = new Set(['SUPER_ADMIN', 'ADMIN', 'MANAGER', 'ACCOUNTANT']);

/**
 * Dedicated read-only-safe Login endpoint.
 * Permitted in STANDBY_READ_ONLY mode because AuthService.login skips DB writes
 * (lastLoginAt & AuditLog) whenever FencingService.isFenced() is true.
 * Business mutations and Server Actions remain strictly blocked by middleware.ts.
 */
export async function POST(request: NextRequest) {
  let rawBody: Record<string, unknown>;
  try {
    const contentType = request.headers.get('content-type') || '';
    if (contentType.includes('application/json')) {
      rawBody = (await request.json()) as Record<string, unknown>;
    } else {
      const formData = await request.formData();
      rawBody = {
        login: formData.get('login')?.toString() || '',
        password: formData.get('password')?.toString() || '',
      };
    }
  } catch {
    return NextResponse.json(
      { success: false, error: 'Некорректный формат запроса' },
      { status: 400 }
    );
  }

  const parsed = loginSchema.safeParse({
    login: typeof rawBody.login === 'string' ? rawBody.login : '',
    password: typeof rawBody.password === 'string' ? rawBody.password : '',
  });

  if (!parsed.success) {
    return NextResponse.json(
      {
        success: false,
        error: parsed.error.errors[0]?.message || 'Заполните обязательные поля',
      },
      { status: 400 }
    );
  }

  try {
    const ipAddress =
      request.headers.get('x-forwarded-for')?.split(',')[0]?.trim() ||
      request.headers.get('x-real-ip') ||
      undefined;
    const userAgent = request.headers.get('user-agent') || undefined;

    const result = await AuthService.login(parsed.data, ipAddress, userAgent);

    const cookieStore = await cookies();
    cookieStore.set(COOKIE_NAME, result.token, {
      httpOnly: true,
      secure: process.env.NODE_ENV === 'production',
      sameSite: 'lax',
      path: '/',
      maxAge: 7 * 24 * 60 * 60,
    });

    const redirectPath = STAFF_ROLES.has(result.user.role) ? '/admin' : '/dashboard';
    return NextResponse.json({
      success: true,
      redirectPath,
      role: result.user.role,
    });
  } catch (err: unknown) {
    if (isTransientConnectionError(err)) {
      return NextResponse.json(
        {
          success: false,
          error: 'База данных временно недоступна. Повторите попытку через несколько секунд.',
        },
        { status: 503 }
      );
    }
    if (err instanceof UnauthorizedError || err instanceof ValidationError) {
      return NextResponse.json(
        { success: false, error: err.message },
        { status: err.statusCode }
      );
    }
    const message = err instanceof Error ? err.message : 'Ошибка авторизации';
    return NextResponse.json({ success: false, error: message }, { status: 401 });
  }
}
