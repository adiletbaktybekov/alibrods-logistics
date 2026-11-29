import { NextResponse } from 'next/server';
import type { NextRequest } from 'next/server';
import { isEdgeClusterFenced, getEdgeClusterState } from './modules/dr/fencing-edge';

/**
 * Enterprise Multi-Tier Disaster Recovery Fencing Middleware.
 * 
 * Intercepts all incoming HTTP traffic at the network edge:
 * 1. Read-only requests (GET, HEAD, OPTIONS): Permitted without disruption.
 * 2. Mutating requests (POST, PUT, PATCH, DELETE, Next-Action):
 *    If Primary is fenced or Maintenance Mode is active, immediately blocks with HTTP 503 PRIMARY_FENCED.
 */
export function middleware(request: NextRequest) {
  const isFenced = isEdgeClusterFenced();

  if (isFenced) {
    const method = request.method.toUpperCase();
    const isMutatingMethod = ['POST', 'PUT', 'PATCH', 'DELETE'].includes(method);
    const hasNextActionHeader = request.headers.has('next-action');
    const state = getEdgeClusterState();

    if (isMutatingMethod || hasNextActionHeader) {
      return NextResponse.json(
        {
          error: 'PRIMARY_FENCED',
          message: 'EU Primary cluster is fenced for Disaster Recovery. All write operations are suspended.',
          status: 503,
          state,
          path: request.nextUrl.pathname,
          timestamp: new Date().toISOString(),
        },
        {
          status: 503,
          headers: {
            'Retry-After': '60',
            'X-Cluster-Fenced': 'true',
            'X-Cluster-State': state,
          },
        }
      );
    }

    const response = NextResponse.next();
    response.headers.set('X-Cluster-Fenced', 'true');
    response.headers.set('X-Cluster-State', state);
    return response;
  }

  return NextResponse.next();
}

export const config = {
  matcher: [
    /*
     * Match all request paths except:
     * - _next/static (static files)
     * - _next/image (image optimization files)
     * - favicon.ico, sitemap.xml, robots.txt (metadata files)
     */
    '/((?!_next/static|_next/image|favicon.ico|sitemap.xml|robots.txt).*)',
  ],
};
