import { describe, it, expect, beforeEach, afterEach } from 'vitest';
const {
  PRODUCTION_ENDPOINT_IDS,
  OLD_ENDPOINT_ID,
  ALLOWED_DATABASE_NAME,
  assertNotProductionUrl,
  inspectUrl,
  verifyTargetDatabase,
} = require('../../scripts/check-db-target.js');

describe('Target Database Security Validator (check-db-target.js)', () => {
  const TEST_STAGING_EP = 'ep-new-isolated-staging-9999';
  const validPooled = `postgresql://neondb_owner:dummySecret123@${TEST_STAGING_EP}-pooler.c-7.eu-central-1.aws.neon.tech/${ALLOWED_DATABASE_NAME}?sslmode=require`;
  const validDirect = `postgresql://neondb_owner:dummySecret123@${TEST_STAGING_EP}.c-7.eu-central-1.aws.neon.tech/${ALLOWED_DATABASE_NAME}?sslmode=require`;

  const PROD_EP = 'ep-restless-wave-b9k0ye9q';
  const prodPooled = `postgresql://neondb_owner:dummySecret123@${PROD_EP}-pooler.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require`;
  const prodDirect = `postgresql://neondb_owner:dummySecret123@${PROD_EP}.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require`;
  const prodWithStagingDbName = `postgresql://neondb_owner:dummySecret123@${PROD_EP}-pooler.c-7.eu-central-1.aws.neon.tech/alibros_staging?sslmode=require`;

  const origStagingEp = process.env.STAGING_ALLOWED_ENDPOINT_ID;
  const origStagingDb = process.env.STAGING_ALLOWED_DATABASE_NAME;

  beforeEach(() => {
    delete process.env.STAGING_ALLOWED_ENDPOINT_ID;
    delete process.env.STAGING_ALLOWED_DATABASE_NAME;
  });

  afterEach(() => {
    if (origStagingEp === undefined) delete process.env.STAGING_ALLOWED_ENDPOINT_ID;
    else process.env.STAGING_ALLOWED_ENDPOINT_ID = origStagingEp;
    if (origStagingDb === undefined) delete process.env.STAGING_ALLOWED_DATABASE_NAME;
    else process.env.STAGING_ALLOWED_DATABASE_NAME = origStagingDb;
  });

  it('hard-blocks confirmed Production endpoint ep-restless-wave-b9k0ye9q (pooled, direct, any DB name)', () => {
    expect(PRODUCTION_ENDPOINT_IDS).toContain(PROD_EP);
    expect(() => assertNotProductionUrl('DATABASE_URL', prodPooled)).toThrow(/CONFIRMED PRODUCTION endpoint/);
    expect(() => assertNotProductionUrl('DIRECT_URL', prodDirect)).toThrow(/CONFIRMED PRODUCTION endpoint/);
    expect(() => assertNotProductionUrl('DATABASE_URL', prodWithStagingDbName)).toThrow(/CONFIRMED PRODUCTION endpoint/);
    expect(() => inspectUrl('DATABASE_URL', prodPooled, false, TEST_STAGING_EP)).toThrow(/CONFIRMED PRODUCTION endpoint/);
    expect(() => inspectUrl('DIRECT_URL', prodDirect, true, TEST_STAGING_EP)).toThrow(/CONFIRMED PRODUCTION endpoint/);
  });

  it('cannot be bypassed by mixing staging DATABASE_URL with Production DIRECT_URL or vice versa', () => {
    expect(() => verifyTargetDatabase(validPooled, prodDirect, TEST_STAGING_EP)).toThrow(/CONFIRMED PRODUCTION endpoint/);
    expect(() => verifyTargetDatabase(prodPooled, validDirect, TEST_STAGING_EP)).toThrow(/CONFIRMED PRODUCTION endpoint/);
  });

  it('cannot be bypassed by setting STAGING_ALLOWED_ENDPOINT_ID to ep-restless-wave-b9k0ye9q', () => {
    process.env.STAGING_ALLOWED_ENDPOINT_ID = PROD_EP;
    expect(() => inspectUrl('DATABASE_URL', validPooled, false)).toThrow(/CONFIRMED PRODUCTION endpoint/);
    expect(() => verifyTargetDatabase(prodPooled, prodDirect)).toThrow(/CONFIRMED PRODUCTION endpoint/);
  });

  it('fails closed when STAGING_ALLOWED_ENDPOINT_ID is not configured', () => {
    expect(() => verifyTargetDatabase(validPooled, validDirect)).toThrow(/No isolated Staging endpoint is configured/);
  });

  it('accepts valid pooled DATABASE_URL and direct DIRECT_URL for a new isolated staging endpoint', () => {
    process.env.STAGING_ALLOWED_ENDPOINT_ID = TEST_STAGING_EP;
    const result = verifyTargetDatabase(validPooled, validDirect);
    expect(result.success).toBe(true);
    expect(result.endpointId).toBe(TEST_STAGING_EP);
    expect(result.database).toBe(ALLOWED_DATABASE_NAME);
    expect(result.pooledHost).toBe(`${TEST_STAGING_EP}-pooler.c-7.eu-central-1.aws.neon.tech`);
    expect(result.directHost).toBe(`${TEST_STAGING_EP}.c-7.eu-central-1.aws.neon.tech`);
  });

  it('rejects old staging backup endpoint (ep-dawn-wildflower-b98aa1ax)', () => {
    const oldPooled = `postgresql://neondb_owner:pass@${OLD_ENDPOINT_ID}-pooler.c-7.eu-central-1.aws.neon.tech/alibros_staging?sslmode=require`;
    expect(() => inspectUrl('DATABASE_URL', oldPooled, false, TEST_STAGING_EP)).toThrow(/OLD staging endpoint/);
  });

  it('rejects explicit production flags in database name or hostname', () => {
    const prodDb = `postgresql://user:pass@${TEST_STAGING_EP}-pooler.c-7.eu-central-1.aws.neon.tech/alibros_production?sslmode=require`;
    const prodHost = `postgresql://user:pass@ep-prod-database-1234.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require`;
    expect(() => inspectUrl('DATABASE_URL', prodDb, false, TEST_STAGING_EP)).toThrow(/production flags/);
    expect(() => inspectUrl('DATABASE_URL', prodHost, false, TEST_STAGING_EP)).toThrow(/production flags/);
  });

  it('rejects non-Neon database', () => {
    const rds = `postgresql://user:pass@mydb.rds.amazonaws.com/neondb?sslmode=require`;
    expect(() => inspectUrl('DATABASE_URL', rds, false, TEST_STAGING_EP)).toThrow(/not a Neon Cloud database/);
  });

  it('rejects wrong endpoint ID', () => {
    const wrongEndpoint = `postgresql://user:pass@ep-random-name-12345678-pooler.c-7.eu-central-1.aws.neon.tech/neondb?sslmode=require`;
    expect(() => inspectUrl('DATABASE_URL', wrongEndpoint, false, TEST_STAGING_EP)).toThrow(/does not match the allowed staging endpoint/);
  });

  it('rejects swap of pooled and direct hosts', () => {
    expect(() => inspectUrl('DATABASE_URL', validDirect, false, TEST_STAGING_EP)).toThrow(/hostname mismatch/);
    expect(() => inspectUrl('DIRECT_URL', validPooled, true, TEST_STAGING_EP)).toThrow(/hostname mismatch/);
  });

  it('rejects database other than allowed staging database', () => {
    const wrongDb = `postgresql://user:pass@${TEST_STAGING_EP}-pooler.c-7.eu-central-1.aws.neon.tech/alibros_staging?sslmode=require`;
    expect(() => inspectUrl('DATABASE_URL', wrongDb, false, TEST_STAGING_EP)).toThrow(/database name 'alibros_staging' is invalid. Expected 'neondb'/);
  });

  it('rejects missing sslmode=require', () => {
    const noSsl = `postgresql://user:pass@${TEST_STAGING_EP}-pooler.c-7.eu-central-1.aws.neon.tech/${ALLOWED_DATABASE_NAME}`;
    expect(() => inspectUrl('DATABASE_URL', noSsl, false, TEST_STAGING_EP)).toThrow(/missing mandatory 'sslmode=require'/);
  });
});
