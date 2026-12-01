import { NextRequest, NextResponse } from 'next/server';
import { cookies } from 'next/headers';

export const dynamic = 'force-dynamic';

const COOKIE_NAME = 'alibros_token';

/**
 * Dedicated zero-DB Logout endpoint.
 * Clears ONLY the HTTP-only auth cookie (requires zero DB writes).
 * Safely permitted in STANDBY_READ_ONLY mode without relaxing business fencing.
 *
 * Uses a safe relative `Location: /login` header with HTTP 303 so redirects never
 * depend on internal container HOSTNAME (e.g. 0.0.0.0:8080) or client Host headers.
 */
export async function POST(request: NextRequest) {
  const cookieStore = await cookies();
  cookieStore.delete(COOKIE_NAME);

  const accept = request.headers.get('accept') || '';
  const response = accept.includes('application/json')
    ? NextResponse.json({ success: true, redirectPath: '/login' })
    : new NextResponse(null, {
        status: 303,
        headers: {
          Location: '/login',
          'Cache-Control': 'no-store',
        },
      });

  response.cookies.set(COOKIE_NAME, '', {
    httpOnly: true,
    secure: process.env.NODE_ENV === 'production',
    sameSite: 'lax',
    path: '/',
    maxAge: 0,
  });

  return response;
}
