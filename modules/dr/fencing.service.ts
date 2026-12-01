import { logger } from '@/lib/logger';
import { PrimaryFencedError } from '@/lib/errors';
import { AuditService } from '@/modules/audit/audit.service';
import { AuditAction } from '@prisma/client';
import { FencingCertificate, FencingState, FencingStatus } from './fencing.types';
import { FencingStateMachine } from './fencing-state-machine';
import { LiveFencingInfrastructureAdapter, MockFencingInfrastructureAdapter } from './fencing-infra.adapter';
import { setEdgeClusterFenced, isStandbyNode, isStandbyWriteAuthorized } from './fencing-edge';

/**
 * Enterprise Application-Level Fencing & Maintenance Mode Service.
 * Protects all write endpoints, Server Actions, and database mutation pathways.
 */
export class FencingService {
  private static mockAdapter = new MockFencingInfrastructureAdapter();
  private static liveAdapter = new LiveFencingInfrastructureAdapter();
  private static useMock = process.env.NODE_ENV === 'test' || !process.env.NEON_API_KEY;

  private static stateMachine = new FencingStateMachine(
    FencingService.useMock ? FencingService.mockAdapter : FencingService.liveAdapter
  );

  private static inMemoryFenced = false;

  /**
   * Sets the active adapter for testing or runtime environment.
   */
  public static setUseMockAdapter(useMock: boolean): void {
    this.useMock = useMock;
    this.stateMachine = new FencingStateMachine(
      useMock ? this.mockAdapter : this.liveAdapter
    );
  }

  public static getMockAdapter(): MockFencingInfrastructureAdapter {
    return this.mockAdapter;
  }

  public static getStateMachine(): FencingStateMachine {
    return this.stateMachine;
  }

  /**
   * Fast-path check: returns true if the application or cluster is fenced against writes.
   * Priority:
   * 1. In-memory flag (set during failover / testing)
   * 2. Environment variables: MAINTENANCE_MODE=true or PRIMARY_FENCED=true
   * 3. State machine status: PRIMARY_FENCED, STANDBY_PROMOTION_ALLOWED, STANDBY_ACTIVE
   */
  public static isFenced(): boolean {
    try {
      if (this.inMemoryFenced) {
        return true;
      }

      if (process.env.MAINTENANCE_MODE === 'true' || process.env.PRIMARY_FENCED === 'true') {
        return true;
      }

      // Safe-by-default: standby nodes cannot accept writes unless explicitly authorized
      if (isStandbyNode() && !isStandbyWriteAuthorized()) {
        return true;
      }

      const state = this.stateMachine.getState();
      return (
        state === FencingState.PRIMARY_FENCED ||
        state === FencingState.STANDBY_PROMOTION_ALLOWED ||
        state === FencingState.STANDBY_ACTIVE ||
        state === FencingState.FENCING_IN_PROGRESS
      );
    } catch (err) {
      logger.error({ err }, 'FENCING_CHECK_ERROR: Failing closed and blocking writes.');
      return true;
    }
  }

  /**
   * Central gate assertion for any mutating operation.
   * Throws PrimaryFencedError (HTTP 503) if fenced.
   */
  public static assertNotFenced(operationName = 'Mutating operation'): void {
    if (this.isFenced()) {
      let currentState = 'FENCING_ERROR_FAIL_CLOSED';
      try {
        currentState = this.stateMachine.getState();
      } catch {
        // Keep fail-closed fallback state string
      }
      logger.warn(
        { operation: operationName, state: currentState },
        'WRITE_MUTATION_BLOCKED: Node is fenced. Operation rejected with PRIMARY_FENCED (503).'
      );
      throw new PrimaryFencedError(
        `Cluster node is fenced for Disaster Recovery. ${operationName} is suspended.`
      );
    }
  }

  /**
   * Returns full fencing status.
   */
  public static getStatus(): FencingStatus {
    const status = this.stateMachine.getStatus();
    return {
      ...status,
      isFenced: this.isFenced(),
    };
  }

  /**
   * Enables Application Maintenance Mode & initiates Multi-Tier Fencing.
   */
  public static async enableFencing(
    operatorId = 'dr-operator',
    reason = 'Disaster Recovery Failover Initiated',
    dbClient?: unknown
  ): Promise<{ success: boolean; certificate?: FencingCertificate; error?: string }> {
    logger.warn({ operatorId, reason }, 'DISASTER_RECOVERY: Initiating Multi-Tier Fencing sequence...');
    
    // Set immediate application-level write block
    this.inMemoryFenced = true;
    setEdgeClusterFenced(true);

    const result = await this.stateMachine.executeFencing({
      operatorId,
      reason,
      dbClient,
    });

    if (!result.success) {
      this.inMemoryFenced = false; // Revert in-memory flag on failure
      setEdgeClusterFenced(false);
      logger.error({ error: result.error }, 'DISASTER_RECOVERY: Fencing sequence failed.');
      return result;
    }

    // Audit log fencing event safely
    await AuditService.log({
      action: AuditAction.UPDATE,
      resource: 'DISASTER_RECOVERY',
      resourceId: 'EU_PRIMARY_FENCED',
      metadata: {
        operatorId,
        reason,
        certificateId: result.certificate?.certificateId,
        state: FencingState.PRIMARY_FENCED,
      },
    }).catch((err) => logger.error({ err }, 'Failed to record DR fencing audit log'));

    return result;
  }

  /**
   * Disables Fencing / Completes Failback back to Primary.
   */
  public static async completeFailback(operatorId = 'dr-operator', reason = 'Failback completed'): Promise<{ success: boolean }> {
    logger.info({ operatorId, reason }, 'DISASTER_RECOVERY: Completing failback to Primary...');
    
    this.stateMachine.completeFailback();
    this.inMemoryFenced = false;
    setEdgeClusterFenced(false);

    await AuditService.log({
      action: AuditAction.UPDATE,
      resource: 'DISASTER_RECOVERY',
      resourceId: 'PRIMARY_RESTORED',
      metadata: {
        operatorId,
        reason,
        state: FencingState.PRIMARY_ACTIVE,
      },
    }).catch((err) => logger.error({ err }, 'Failed to record DR failback audit log'));

    return { success: true };
  }

  /**
   * Resets in-memory fencing state (strictly for tests).
   */
  public static resetForTest(): void {
    this.inMemoryFenced = false;
    setEdgeClusterFenced(false);
    delete process.env.MAINTENANCE_MODE;
    delete process.env.PRIMARY_FENCED;
    delete process.env.APP_ROLE;
    delete process.env.APP_REGION;
    delete process.env.STANDBY_WRITE_ENABLED;
    this.mockAdapter.reset();
    this.stateMachine.resetToPrimaryActive();
  }
}
