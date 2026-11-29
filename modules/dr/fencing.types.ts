/**
 * Multi-Tier Fencing State Machine Types for AliBros Disaster Recovery
 */

export enum FencingState {
  PRIMARY_ACTIVE = 'PRIMARY_ACTIVE',
  FENCING_IN_PROGRESS = 'FENCING_IN_PROGRESS',
  PRIMARY_FENCED = 'PRIMARY_FENCED',
  STANDBY_PROMOTION_ALLOWED = 'STANDBY_PROMOTION_ALLOWED',
  STANDBY_ACTIVE = 'STANDBY_ACTIVE',
  FAILBACK_IN_PROGRESS = 'FAILBACK_IN_PROGRESS',
}

export interface FencingCertificate {
  version: '1.0';
  certificateId: string;
  fencedAt: string;
  primaryNodeId: string;
  operatorId: string;
  reason: string;
  tier1ApplicationFenced: boolean;
  tier2InfrastructureFenced: boolean;
  neonComputeSuspended: boolean;
  activeSessionsTerminated: number;
  databaseReadOnlySet: boolean;
  signature: string; // HMAC-SHA256 signature
}

export interface FencingStatus {
  currentState: FencingState;
  isFenced: boolean;
  allowsStandbyPromotion: boolean;
  lastStateChange: string;
  operatorId?: string;
  reason?: string;
  certificate?: FencingCertificate;
  error?: string;
}

export interface FencingInfraResult {
  success: boolean;
  target: 'NEON' | 'VERCEL' | 'DATABASE';
  operation: string;
  details?: Record<string, unknown>;
  error?: string;
}

export interface IFencingInfrastructureAdapter {
  suspendPrimaryCompute(projectId: string, endpointId: string): Promise<FencingInfraResult>;
  verifyComputeSuspended(projectId: string, endpointId: string): Promise<boolean>;
  terminateActiveConnections(dbClient?: unknown): Promise<number>;
  setDatabaseReadOnly(dbClient?: unknown): Promise<FencingInfraResult>;
  revokeVercelTraffic(projectId: string): Promise<FencingInfraResult>;
  isNetworkReachable(region: 'EU' | 'RU'): Promise<boolean>;
}
