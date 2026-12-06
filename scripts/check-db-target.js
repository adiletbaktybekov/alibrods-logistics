const { URL } = require('url');

// ============================================================================
// CONFIRMED PRODUCTION & PROTECTED ENDPOINTS (UNCONDITIONALLY BLOCKED)
// ============================================================================
// Confirmed via Vercel Production runtime diagnostic (commit 1cbfd605, 2026-12-06):
//   ep-restless-wave-b9k0ye9q / neondb (PostgreSQL 18.7) is LIVE PRODUCTION!
const PRODUCTION_ENDPOINT_IDS = Object.freeze([
  'ep-restless-wave-b9k0ye9q',
]);

// Legacy staging instance preserved as immutable backup — also unconditionally blocked.
const OLD_ENDPOINT_ID = 'ep-dawn-wildflower-b98aa1ax';

// Until a brand-new isolated Staging Neon branch/project is created and approved,
// ALLOWED_ENDPOINT_ID defaults to null (fail-closed).
// Once provisioned, set STAGING_ALLOWED_ENDPOINT_ID (or update this constant) to the new endpoint ID.
const ALLOWED_DATABASE_NAME = 'neondb';

function getAllowedStagingEndpointId(overrideEndpointId) {
  const candidate = (overrideEndpointId || process.env.STAGING_ALLOWED_ENDPOINT_ID || '').trim();
  if (!candidate) {
    return null;
  }
  const lower = candidate.toLowerCase();
  if (PRODUCTION_ENDPOINT_IDS.some((id) => lower.includes(id))) {
    throw new Error(
      `[FATAL] STAGING_ALLOWED_ENDPOINT_ID ('${candidate}') matches a CONFIRMED PRODUCTION endpoint! ` +
      `Bypassing Production protection is strictly forbidden.`
    );
  }
  if (lower.includes(OLD_ENDPOINT_ID)) {
    throw new Error(
      `[FATAL] STAGING_ALLOWED_ENDPOINT_ID ('${candidate}') matches the OLD staging backup endpoint ('${OLD_ENDPOINT_ID}').`
    );
  }
  return candidate;
}

/**
 * Unconditionally blocks any URL targeting confirmed Production or immutable backup endpoints.
 * Safe to call from any script, test, seed, or migration guard.
 * @param {'DATABASE_URL' | 'DIRECT_URL' | string} name
 * @param {string | undefined} rawUrl
 */
function assertNotProductionUrl(name, rawUrl) {
  if (!rawUrl) {
    throw new Error(`[FATAL] ${name} is not set in environment.`);
  }

  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch (err) {
    throw new Error(`[FATAL] Failed to parse ${name}: invalid URL format.`);
  }

  const hostname = (parsed.hostname || '').toLowerCase();
  const dbName = parsed.pathname.replace(/^\//, '');

  // 1. Hard-block confirmed Production Neon endpoints (pooled OR direct, any DB name)
  for (const prodId of PRODUCTION_ENDPOINT_IDS) {
    if (hostname.includes(prodId)) {
      throw new Error(
        `[FATAL] ${name} points to CONFIRMED PRODUCTION endpoint ('${prodId}'). ` +
        `All staging, test, seed, E2E, and local migration commands are STRICTLY BLOCKED against Production!`
      );
    }
  }

  // 2. Hard-block old staging / immutable backup endpoint
  if (hostname.includes(OLD_ENDPOINT_ID)) {
    throw new Error(
      `[FATAL] ${name} points to OLD staging endpoint ('${OLD_ENDPOINT_ID}'). ` +
      `This instance is preserved as an immutable backup and is strictly blocked.`
    );
  }

  // 3. Hard-block explicit production flags in hostname or database name
  if (dbName.toLowerCase().includes('prod') || hostname.includes('prod')) {
    throw new Error(
      `[FATAL] ${name} contains production flags in hostname or database name! Aborting.`
    );
  }

  return {
    host: parsed.hostname,
    database: dbName,
    isPooled: hostname.includes('-pooler'),
    sslMode: parsed.searchParams.get('sslmode'),
  };
}

/**
 * Validates a single PostgreSQL connection URL for safety and compliance with the isolated Staging branch.
 * Fail-closed: rejects everything until a new isolated Staging endpoint is configured.
 * @param {'DATABASE_URL' | 'DIRECT_URL'} name
 * @param {string | undefined} rawUrl
 * @param {boolean} isDirect
 * @param {string} [allowedEndpointOverride]
 * @returns {{ host: string, database: string, isPooled: boolean, endpointId: string }}
 */
function inspectUrl(name, rawUrl, isDirect = false, allowedEndpointOverride) {
  const base = assertNotProductionUrl(name, rawUrl);
  const hostname = base.host;
  const dbName = base.database;
  const sslMode = base.sslMode;

  // 4. Must be Neon Cloud
  if (!hostname.toLowerCase().includes('neon.tech')) {
    throw new Error(`[FATAL] ${name} host '${hostname}' is not a Neon Cloud database! Aborting.`);
  }

  // 5. Fail-closed unless an isolated Staging endpoint ID is explicitly configured
  const allowedEndpointId = getAllowedStagingEndpointId(allowedEndpointOverride);
  if (!allowedEndpointId) {
    throw new Error(
      `[FATAL] No isolated Staging endpoint is configured (STAGING_ALLOWED_ENDPOINT_ID is unset). ` +
      `Previous endpoint '${PRODUCTION_ENDPOINT_IDS[0]}' is CONFIRMED PRODUCTION and permanently blocked. ` +
      `Provision a new isolated Staging Neon branch/project before running staging commands.`
    );
  }

  // 6. Must match the configured isolated staging endpoint ID
  if (!hostname.startsWith(allowedEndpointId)) {
    throw new Error(
      `[FATAL] ${name} host '${hostname}' does not match the allowed staging endpoint '${allowedEndpointId}'.`
    );
  }

  // 7. Check host type (pooled vs direct)
  const expectedPooledPrefix = `${allowedEndpointId}-pooler.`;
  const expectedDirectPrefix = `${allowedEndpointId}.`;
  if (isDirect && !hostname.startsWith(expectedDirectPrefix)) {
    throw new Error(
      `[FATAL] ${name} hostname mismatch. Expected direct host starting with '${expectedDirectPrefix}', but received '${hostname}'.`
    );
  }
  if (!isDirect && !hostname.startsWith(expectedPooledPrefix)) {
    throw new Error(
      `[FATAL] ${name} hostname mismatch. Expected pooled host starting with '${expectedPooledPrefix}', but received '${hostname}'.`
    );
  }

  // 8. Database name must match allowed staging database
  const expectedDbName = (process.env.STAGING_ALLOWED_DATABASE_NAME || ALLOWED_DATABASE_NAME).trim();
  if (dbName !== expectedDbName) {
    throw new Error(
      `[FATAL] ${name} database name '${dbName}' is invalid. Expected '${expectedDbName}'.`
    );
  }

  // 9. SSL mode must be require
  if (sslMode !== 'require') {
    throw new Error(
      `[FATAL] ${name} missing mandatory 'sslmode=require' query parameter.`
    );
  }

  return {
    host: hostname,
    database: dbName,
    isPooled: hostname.includes('-pooler'),
    endpointId: allowedEndpointId,
  };
}

/**
 * Validates BOTH DATABASE_URL and DIRECT_URL for the isolated Neon Staging branch.
 * Prevents bypasses where one URL is staging and the other points to Production.
 * @param {string | undefined} databaseUrl
 * @param {string | undefined} directUrl
 * @param {string} [allowedEndpointOverride]
 */
function verifyTargetDatabase(databaseUrl, directUrl, allowedEndpointOverride) {
  // Always check both URLs against Production blocklist first
  assertNotProductionUrl('DATABASE_URL', databaseUrl);
  assertNotProductionUrl('DIRECT_URL', directUrl);

  const dbResult = inspectUrl('DATABASE_URL', databaseUrl, false, allowedEndpointOverride);
  const directResult = inspectUrl('DIRECT_URL', directUrl, true, allowedEndpointOverride);

  return {
    success: true,
    endpointId: dbResult.endpointId,
    database: dbResult.database,
    pooledHost: dbResult.host,
    directHost: directResult.host,
  };
}

function runCliCheck() {
  console.log('=== Checking Target Database Safety (Production-Blocked / Isolated Staging Guard) ===');

  try {
    const res = verifyTargetDatabase(process.env.DATABASE_URL, process.env.DIRECT_URL);
    console.log('[TARGET CHECK] DATABASE_URL:');
    console.log(`  - Host: ${res.pooledHost}`);
    console.log(`  - Database: ${res.database}`);
    console.log('  - Is Pooled: YES');
    console.log('  - Is Allowed Staging Endpoint: YES');
    console.log('  - Is Production: NO (SAFE)');

    console.log('\n[TARGET CHECK] DIRECT_URL:');
    console.log(`  - Host: ${res.directHost}`);
    console.log(`  - Database: ${res.database}`);
    console.log('  - Is Direct: YES');
    console.log('  - Is Allowed Staging Endpoint: YES');
    console.log('  - Is Production: NO (SAFE)');

    console.log(`\n[SUCCESS] Confirmed target is strictly isolated Neon Staging (${res.endpointId}/${res.database}).`);
  } catch (err) {
    console.error(err.message);
    process.exit(1);
  }
}

if (require.main === module) {
  runCliCheck();
}

module.exports = {
  PRODUCTION_ENDPOINT_IDS,
  OLD_ENDPOINT_ID,
  ALLOWED_DATABASE_NAME,
  getAllowedStagingEndpointId,
  assertNotProductionUrl,
  inspectUrl,
  verifyTargetDatabase,
};
