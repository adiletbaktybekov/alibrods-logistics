import { NextRequest, NextResponse } from 'next/server';
import { cookies } from 'next/headers';

export const dynamic = 'force-dynamic';

const COOKIE_NAME = 'alibros_token';

/**
 * Dedicated zero-DB Logout endpoint.
 * Clears ONLY the HTTP-only auth cookie (requires zero DB writes).
 * Safely permitted in STANDBY_READ_ONLY mode without relaxing business fencing.
 */
export async function POST(request: NextRequest) {
  const cookieStore = await cookies();
  cookieStore.delete(COOKIE_NAME);

  const accept = request.headers.get('accept') || '';
  if (accept.includes('application/json')) {
    return NextResponse.json({ success: true, redirectPath: '/login' });
  }

  return NextResponse.redirect(new URL('/login', request.url), { status: 303 });
}
