/**
 * Edge-compatible Fencing checker for Next.js Middleware.
 * Strictly avoids importing Node.js native modules (crypto, fs, child_process)
 * or heavy ORMs (Prisma) so that Next.js Edge Runtime compiles cleanly with 0 warnings.
 */

export function isEdgeClusterFenced(): boolean {
  if (process.env.MAINTENANCE_MODE === 'true' || process.env.PRIMARY_FENCED === 'true') {
    return true;
  }

  return Boolean((globalThis as any).__ALIBROS_FENCED__);
}

export function setEdgeClusterFenced(fenced: boolean): void {
  (globalThis as any).__ALIBROS_FENCED__ = fenced;
}

export function getEdgeClusterState(): string {
  if (isEdgeClusterFenced()) {
    return 'PRIMARY_FENCED';
  }
  return 'PRIMARY_ACTIVE';
}
