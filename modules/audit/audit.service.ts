import { prisma } from '@/database/prisma';
import { logger } from '@/lib/logger';
import { CreateAuditLogDto, createAuditLogSchema } from './audit.dto';

export class AuditService {
  public static async log(dto: CreateAuditLogDto): Promise<void> {
    if (!process.env.DATABASE_URL) {
      return;
    }
    try {
      const parsed = createAuditLogSchema.safeParse(dto);
      const data = parsed.success ? parsed.data : dto;
      await prisma.auditLog.create({
        data: {
          userId: parsed.success ? data.userId : undefined,
          action: data.action,
          resource: data.resource,
          resourceId: data.resourceId,
          ipAddress: data.ipAddress,
          userAgent: data.userAgent,
          oldValue: data.oldValue ? (data.oldValue as object) : undefined,
          newValue: data.newValue ? (data.newValue as object) : undefined,
          metadata: data.metadata ? (data.metadata as object) : undefined,
        },
      });
    } catch (err) {
      // Audit failure must be logged to pino but not crash the primary flow
      logger.error({ err, auditDto: dto }, 'Failed to persist audit log entry to database');
    }
  }
}
