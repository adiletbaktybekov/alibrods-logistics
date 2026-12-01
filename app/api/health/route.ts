import { NextResponse } from 'next/server';
import { prisma } from '@/database/prisma';
import { FencingService } from '@/modules/dr/fencing.service';
import { getEdgeClusterState, isStandbyNode, isStandbyWriteAuthorized } from '@/modules/dr/fencing-edge';

export const dynamic = 'force-dynamic';

export async function GET() {
  const startTime = Date.now();
  let dbStatus: 'connected' | 'unavailable' | 'not_configured' = 'not_configured';

  if (process.env.DATABASE_URL) {
    try {
      // Light ping with bounded 5s timeout so healthcheck never hangs on network partition
      await Promise.race([
        prisma.$queryRaw`SELECT 1`,
        new Promise<never>((_, reject) =>
          setTimeout(() => reject(new Error('DB_HEALTH_TIMEOUT')), 5000)
        ),
      ]);
      dbStatus = 'connected';
    } catch {
      dbStatus = 'unavailable';
    }
  }

  const responseTimeMs = Date.now() - startTime;
  const isFenced = FencingService.isFenced();
  const isDbHealthy = dbStatus === 'connected' || (!process.env.DATABASE_URL && process.env.NODE_ENV !== 'production');
  const httpStatus = isDbHealthy ? 200 : 503;
  const overallStatus = isDbHealthy ? 'healthy' : 'degraded';

  return NextResponse.json(
    {
      status: overallStatus,
      timestamp: new Date().toISOString(),
      uptimeSeconds: Math.floor(process.uptime()),
      gitCommit: process.env.VERCEL_GIT_COMMIT_SHA || process.env.APP_GIT_COMMIT || 'local',
      environment: process.env.NODE_ENV || 'development',
      runtime: process.env.VERCEL ? 'vercel' : 'standalone',
      region: (process.env.APP_REGION || 'eu').trim().toLowerCase(),
      role: isStandbyNode() ? 'standby' : 'primary',
      fencing: {
        isFenced,
        writeAllowed: !isFenced,
        state: getEdgeClusterState(),
        standbyWriteEnabled: isStandbyWriteAuthorized(),
      },
      services: {
        api: 'online',
        database: dbStatus,
      },
      performance: {
        responseTimeMs,
        memoryUsageMb: Math.round(process.memoryUsage().heapUsed / 1024 / 1024),
      },
    },
    { status: httpStatus }
  );
}
