/**
 * Edge-compatible Fencing checker for Next.js Middleware.
 * Strictly avoids importing Node.js native modules (crypto, fs, child_process)
 * or heavy ORMs (Prisma) so that Next.js Edge Runtime compiles cleanly with 0 warnings.
 *
 * Safe-by-default invariant:
 * - Explicit fencing flags (`PRIMARY_FENCED=true`, `MAINTENANCE_MODE=true`) always block writes.
 * - A standby node (`APP_ROLE=standby` or `APP_REGION=ru`) is FENCED by default
 *   and CANNOT accept writes unless `STANDBY_WRITE_ENABLED=true` is explicitly set.
 * - Any unexpected evaluation error fails CLOSED (returns true -> blocks writes).
 */

export function isStandbyNode(): boolean {
  const role = (process.env.APP_ROLE || '').trim().toLowerCase();
  const region = (process.env.APP_REGION || '').trim().toLowerCase();
  return role === 'standby' || region === 'ru';
}

export function isStandbyWriteAuthorized(): boolean {
  return process.env.STANDBY_WRITE_ENABLED === 'true';
}

export function isEdgeClusterFenced(): boolean {
  try {
    if (process.env.MAINTENANCE_MODE === 'true' || process.env.PRIMARY_FENCED === 'true') {
      return true;
    }

    if (Boolean((globalThis as any).__ALIBROS_FENCED__)) {
      return true;
    }

    // Safe-by-default: standby nodes must NOT accept writes unless explicitly promoted
    if (isStandbyNode() && !isStandbyWriteAuthorized()) {
      return true;
    }

    return false;
  } catch {
    // Fail-closed: if fencing check throws, block writes
    return true;
  }
}

export function setEdgeClusterFenced(fenced: boolean): void {
  (globalThis as any).__ALIBROS_FENCED__ = fenced;
}

export function getEdgeClusterState(): string {
  try {
    if (process.env.MAINTENANCE_MODE === 'true' || process.env.PRIMARY_FENCED === 'true') {
      return 'PRIMARY_FENCED';
    }
    if (Boolean((globalThis as any).__ALIBROS_FENCED__)) {
      return 'PRIMARY_FENCED';
    }
    if (isStandbyNode()) {
      return isStandbyWriteAuthorized() ? 'STANDBY_ACTIVE' : 'STANDBY_READ_ONLY';
    }
    return 'PRIMARY_ACTIVE';
  } catch {
    return 'FENCING_ERROR_FAIL_CLOSED';
  }
}
