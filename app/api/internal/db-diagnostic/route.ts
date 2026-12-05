import { NextRequest, NextResponse } from 'next/server';
import { prisma } from '@/database/prisma';
import { isCronAuthorized } from '@/lib/security/cron-auth';
import { getCurrentUser } from '@/app/actions/auth';

export const dynamic = 'force-dynamic';

function detectDbProvider(hostname: string): string {
  const h = hostname.toLowerCase();
  if (h.endsWith('.neon.tech')) return 'Neon';
  if (h.endsWith('.supabase.co') || h.endsWith('.supabase.com')) return 'Supabase';
  if (h.endsWith('.rds.amazonaws.com')) return 'AWS RDS';
  if (h.endsWith('.mdb.yandexcloud.net')) return 'Yandex Managed PostgreSQL';
  if (h.endsWith('.prisma-data.net') || h.endsWith('.db.prisma.io')) return 'Prisma Postgres';
  if (h.endsWith('.rlwy.net') || h.endsWith('.railway.app')) return 'Railway';
  if (h.endsWith('.render.com')) return 'Render PostgreSQL';
  return 'Unknown / Custom PostgreSQL';
}

function extractSafeHostname(rawUrl: string | undefined): string | null {
  if (!rawUrl) return null;
  try {
    const parsed = new URL(rawUrl);
    return parsed.hostname || null;
  } catch {
    return null;
  }
}

interface DbDiagRow {
  database_name: string;
  pg_version: string;
  db_size_pretty: string;
  db_size_bytes: string;
}

export async function GET(request: NextRequest) {
  const noStoreHeaders = { 'Cache-Control': 'no-store, max-age=0' };

  // 1. Restrict strictly to Vercel Production runtime
  if (process.env.VERCEL_ENV !== 'production') {
    return NextResponse.json(
      { error: 'Forbidden: restricted to Vercel Production runtime' },
      { status: 403, headers: noStoreHeaders }
    );
  }

  // 2. Require existing strong authorization: either CRON_SECRET Bearer token or active ADMIN/SUPER_ADMIN session
  const cronOk = isCronAuthorized(
    request.headers.get('authorization'),
    process.env.CRON_SECRET
  );

  let adminOk = false;
  if (!cronOk) {
    const user = await getCurrentUser();
    adminOk = Boolean(
      user && (user.role === 'SUPER_ADMIN' || user.role === 'ADMIN')
    );
  }

  if (!cronOk && !adminOk) {
    return NextResponse.json(
      { error: 'Unauthorized' },
      { status: 401, headers: noStoreHeaders }
    );
  }

  // 3. Extract ONLY hostname from DATABASE_URL (never log or return credentials/URI/query)
  const hostname = extractSafeHostname(process.env.DATABASE_URL);
  if (!hostname) {
    return NextResponse.json(
      { error: 'Database configuration unavailable' },
      { status: 500, headers: noStoreHeaders }
    );
  }

  try {
    // 4. Execute strictly read-only SQL query via existing Prisma singleton
    const rows = await prisma.$queryRaw<DbDiagRow[]>`
      SELECT
        current_database() AS database_name,
        version() AS pg_version,
        pg_size_pretty(pg_database_size(current_database())) AS db_size_pretty,
        pg_database_size(current_database())::text AS db_size_bytes
    `;

    const row = rows[0];
    if (!row) {
      return NextResponse.json(
        { error: 'Read-only diagnostic query returned no rows' },
        { status: 500, headers: noStoreHeaders }
      );
    }

    return NextResponse.json(
      {
        dbProvider: detectDbProvider(hostname),
        hostname,
        isPooled: hostname.includes('-pooler'),
        databaseName: row.database_name,
        pgVersion: row.pg_version,
        dbSizePretty: row.db_size_pretty,
        dbSizeBytes: row.db_size_bytes,
        vercelEnv: process.env.VERCEL_ENV,
        gitCommitSha: process.env.VERCEL_GIT_COMMIT_SHA || 'unknown',
      },
      { status: 200, headers: noStoreHeaders }
    );
  } catch {
    // Never forward raw DB/driver errors that might reference connection details
    return NextResponse.json(
      { error: 'Read-only database diagnostic failed' },
      { status: 500, headers: noStoreHeaders }
    );
  }
}
