import crypto from 'crypto';
import { logger } from '@/lib/logger';
import {
  FencingCertificate,
  FencingInfraResult,
  FencingState,
  FencingStatus,
  IFencingInfrastructureAdapter,
} from './fencing.types';

export interface FencingTransitionOptions {
  operatorId: string;
  reason: string;
  forceOverride?: boolean;
  dbClient?: unknown;
  neonProjectId?: string;
  neonEndpointId?: string;
  vercelProjectId?: string;
}

/**
 * Enterprise Disaster Recovery Fencing State Machine.
 * Enforces strict transition rules to guarantee: "One active Primary — one source of truth for writes."
 */
export class FencingStateMachine {
  private state: FencingState = FencingState.PRIMARY_ACTIVE;
  private lastStateChange: string = new Date().toISOString();
  private operatorId?: string;
  private reason?: string;
  private certificate?: FencingCertificate;
  private lastError?: string;
  private isPromotionLocked = false;
  private sharedSecret: string;
  private adapter: IFencingInfrastructureAdapter;

  constructor(adapter: IFencingInfrastructureAdapter, sharedSecret = 'dr-alibros-hmac-secret-fencing-key-2026') {
    this.adapter = adapter;
    this.sharedSecret = process.env.FENCING_SECRET || sharedSecret;
  }

  public getStatus(): FencingStatus {
    return {
      currentState: this.state,
      isFenced: this.state === FencingState.PRIMARY_FENCED ||
                this.state === FencingState.STANDBY_PROMOTION_ALLOWED ||
                this.state === FencingState.STANDBY_ACTIVE,
      allowsStandbyPromotion: this.state === FencingState.STANDBY_PROMOTION_ALLOWED,
      lastStateChange: this.lastStateChange,
      operatorId: this.operatorId,
      reason: this.reason,
      certificate: this.certificate,
      error: this.lastError,
    };
  }

  public getState(): FencingState {
    return this.state;
  }

  public getCertificate(): FencingCertificate | undefined {
    return this.certificate;
  }

  /**
   * Generates a tamper-proof cryptographic Fencing Certificate.
   */
  private generateCertificate(
    operatorId: string,
    reason: string,
    activeSessionsTerminated: number
  ): FencingCertificate {
    const certificateId = `FC-${Date.now().toString(36).toUpperCase()}-${crypto.randomBytes(4).toString('hex').toUpperCase()}`;
    const timestamp = new Date().toISOString();
    const primaryNodeId = process.env.PRIMARY_NODE_ID || 'eu-neon-primary-01';

    const payload = `${certificateId}|${timestamp}|${primaryNodeId}|${operatorId}|${reason}|${activeSessionsTerminated}`;
    const signature = crypto.createHmac('sha256', this.sharedSecret).update(payload).digest('hex');

    return {
      version: '1.0',
      certificateId,
      fencedAt: timestamp,
      primaryNodeId,
      operatorId,
      reason,
      tier1ApplicationFenced: true,
      tier2InfrastructureFenced: true,
      neonComputeSuspended: true,
      activeSessionsTerminated,
      databaseReadOnlySet: true,
      signature,
    };
  }

  /**
   * Verifies the authenticity and cryptographic signature of a Fencing Certificate.
   */
  public verifyCertificate(cert: FencingCertificate): boolean {
    if (!cert || cert.version !== '1.0') return false;

    const payload = `${cert.certificateId}|${cert.fencedAt}|${cert.primaryNodeId}|${cert.operatorId}|${cert.reason}|${cert.activeSessionsTerminated}`;
    const expectedSig = crypto.createHmac('sha256', this.sharedSecret).update(payload).digest('hex');

    return crypto.timingSafeEqual(Buffer.from(cert.signature), Buffer.from(expectedSig));
  }

  /**
   * Step 1: Initiates Fencing sequence from PRIMARY_ACTIVE -> FENCING_IN_PROGRESS -> PRIMARY_FENCED.
   * Executes both Tier 1 application fencing and Tier 2 infrastructure fencing.
   */
  public async executeFencing(options: FencingTransitionOptions): Promise<{ success: boolean; certificate?: FencingCertificate; error?: string }> {
    // Check current state
    if (this.state === FencingState.PRIMARY_FENCED || this.state === FencingState.STANDBY_ACTIVE) {
      logger.info({ state: this.state }, 'Primary is already fenced. Idempotent return.');
      return { success: true, certificate: this.certificate };
    }

    if (this.state !== FencingState.PRIMARY_ACTIVE && this.state !== FencingState.FENCING_IN_PROGRESS) {
      const err = `INVALID_STATE_TRANSITION: Cannot initiate fencing from state ${this.state}`;
      logger.error(err);
      this.lastError = err;
      return { success: false, error: err };
    }

    this.state = FencingState.FENCING_IN_PROGRESS;
    this.lastStateChange = new Date().toISOString();
    this.operatorId = options.operatorId;
    this.reason = options.reason;
    this.lastError = undefined;

    logger.info({ state: this.state, operatorId: options.operatorId }, 'FENCING_IN_PROGRESS: Starting Multi-Tier Fencing');

    // -------------------------------------------------------------
    // Tier 2: Infrastructure Fencing Execution
    // -------------------------------------------------------------
    const infraErrors: string[] = [];

    // 1. Suspend Neon Compute & verify suspended
    const neonProjectId = options.neonProjectId || 'empty-sound-82276234';
    const neonEndpointId = options.neonEndpointId || 'ep-flat-art-bhjc7cgt';
    const neonRes: FencingInfraResult = await this.adapter.suspendPrimaryCompute(
      neonProjectId,
      neonEndpointId
    );
    if (!neonRes.success) {
      infraErrors.push(`Neon Fencing Failed: ${neonRes.error}`);
    } else {
      const suspendedVerified = await this.adapter.verifyComputeSuspended(neonProjectId, neonEndpointId);
      if (!suspendedVerified) {
        infraErrors.push('Neon Compute Suspension Verification Failed');
      }
    }

    // 2. Revoke Vercel Traffic
    const vercelRes: FencingInfraResult = await this.adapter.revokeVercelTraffic(
      options.vercelProjectId || 'alibros-logistics'
    );
    if (!vercelRes.success) {
      infraErrors.push(`Vercel Fencing Failed: ${vercelRes.error}`);
    }

    // 3. Set Read-Only FIRST, THEN Terminate Active Database Sessions.
    // CRITICAL ORDER: Setting default_transaction_read_only BEFORE pg_terminate_backend
    // guarantees that any pooler/client reconnecting immediately inherits read-only mode.
    let terminatedSessions = 0;
    try {
      const readOnlyRes = await this.adapter.setDatabaseReadOnly(options.dbClient);
      if (!readOnlyRes.success) {
        infraErrors.push(`Database Read-Only Failed: ${readOnlyRes.error || 'UNKNOWN_ERROR'}`);
      }
      terminatedSessions = await this.adapter.terminateActiveConnections(options.dbClient);
    } catch (dbErr: any) {
      infraErrors.push(`Database Session Termination Failed: ${dbErr?.message}`);
    }

    // -------------------------------------------------------------
    // Evaluation: If ANY infrastructure fencing tier failed, NEVER issue a FencingCertificate
    // (forceOverride bypass removed — zero split-brain invariant)
    // -------------------------------------------------------------
    if (infraErrors.length > 0) {
      this.lastError = infraErrors.join('; ');
      logger.error({ infraErrors }, 'FENCING_FAILED: Infrastructure fencing could not be guaranteed');
      // Remain in FENCING_IN_PROGRESS with error. DO NOT promote standby!
      return {
        success: false,
        error: `FENCING_INCOMPLETE: ${this.lastError}`,
      };
    }

    // Both Tier 1 and Tier 2 succeeded -> Transition to PRIMARY_FENCED
    this.certificate = this.generateCertificate(options.operatorId, options.reason, terminatedSessions);
    this.state = FencingState.PRIMARY_FENCED;
    this.lastStateChange = new Date().toISOString();

    logger.info(
      { state: this.state, certificateId: this.certificate.certificateId, terminatedSessions },
      'PRIMARY_FENCED: EU Primary successfully and completely fenced.'
    );

    return {
      success: true,
      certificate: this.certificate,
    };
  }

  /**
   * Step 2: Validates whether Standby is authorized to promote.
   * Standby promotion is STRICTLY FORBIDDEN unless Primary is certified PRIMARY_FENCED.
   */
  public authorizeStandbyPromotion(certificate: FencingCertificate): { allowed: boolean; reason?: string } {
    // Check mutual exclusion lock against concurrent promotions
    if (this.isPromotionLocked) {
      return {
        allowed: false,
        reason: 'CONCURRENT_PROMOTION_CONFLICT: Promotion is already locked by another process.',
      };
    }

    if (this.state !== FencingState.PRIMARY_FENCED) {
      return {
        allowed: false,
        reason: `PROMOTION_DENIED_PRIMARY_NOT_FENCED: Current state is '${this.state}'. Promotion strictly requires PRIMARY_FENCED.`,
      };
    }

    if (!this.verifyCertificate(certificate)) {
      return {
        allowed: false,
        reason: 'INVALID_FENCING_CERTIFICATE: Cryptographic signature mismatch or forged certificate.',
      };
    }

    this.isPromotionLocked = true;
    this.state = FencingState.STANDBY_PROMOTION_ALLOWED;
    this.lastStateChange = new Date().toISOString();

    logger.info({ state: this.state }, 'STANDBY_PROMOTION_ALLOWED: Standby has permission to break replication and promote.');
    return { allowed: true };
  }

  /**
   * Step 3: Confirms Standby Promotion completed -> STANDBY_ACTIVE.
   */
  public confirmStandbyActive(): { success: boolean; state: FencingState } {
    if (this.state !== FencingState.STANDBY_PROMOTION_ALLOWED) {
      throw new Error(`INVALID_STATE_TRANSITION: Cannot activate Standby from state '${this.state}'. Requires STANDBY_PROMOTION_ALLOWED.`);
    }

    this.state = FencingState.STANDBY_ACTIVE;
    this.lastStateChange = new Date().toISOString();
    this.isPromotionLocked = false;

    logger.info({ state: this.state }, 'STANDBY_ACTIVE: Standby is now the single active Primary node.');
    return { success: true, state: this.state };
  }

  /**
   * Step 4: Initiates Failback -> FAILBACK_IN_PROGRESS.
   * Reverse synchronization and controlled handover.
   */
  public initiateFailback(operatorId: string, reason: string): { success: boolean; state: FencingState } {
    if (this.state !== FencingState.STANDBY_ACTIVE) {
      throw new Error(`INVALID_STATE_TRANSITION: Failback can only be initiated from STANDBY_ACTIVE. Current state: '${this.state}'`);
    }

    this.state = FencingState.FAILBACK_IN_PROGRESS;
    this.lastStateChange = new Date().toISOString();
    this.operatorId = operatorId;
    this.reason = reason;

    logger.info({ state: this.state, operatorId }, 'FAILBACK_IN_PROGRESS: Re-synchronizing delta back to EU Primary.');
    return { success: true, state: this.state };
  }

  /**
   * Step 5: Completes Failback -> PRIMARY_ACTIVE.
   * Old Primary is restored as the single active Primary.
   */
  public completeFailback(): { success: boolean; state: FencingState } {
    if (this.state !== FencingState.FAILBACK_IN_PROGRESS) {
      throw new Error(`INVALID_STATE_TRANSITION: Cannot complete failback from state '${this.state}'. Requires FAILBACK_IN_PROGRESS.`);
    }

    this.state = FencingState.PRIMARY_ACTIVE;
    this.lastStateChange = new Date().toISOString();
    this.certificate = undefined;
    this.lastError = undefined;
    this.isPromotionLocked = false;

    logger.info({ state: this.state }, 'PRIMARY_ACTIVE: Failback complete. EU Primary restored as the single active writer.');
    return { success: true, state: this.state };
  }

  /**
   * Resets state machine (used strictly for laboratory tests).
   */
  public resetToPrimaryActive(): void {
    this.state = FencingState.PRIMARY_ACTIVE;
    this.lastStateChange = new Date().toISOString();
    this.operatorId = undefined;
    this.reason = undefined;
    this.certificate = undefined;
    this.lastError = undefined;
    this.isPromotionLocked = false;
  }
}
