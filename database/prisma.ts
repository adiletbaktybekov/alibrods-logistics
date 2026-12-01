import 'server-only';
import { PrismaClient } from '@prisma/client';
import { logger } from '@/lib/logger';
import { env } from '@/config/env';
import { isReadOnlyPrismaOperation, withReadRetry } from './prisma-retry';

declare global {
  // eslint-disable-next-line no-var
  var __globalPrismaClient: PrismaClient | undefined;
}

export function createPrismaClient(datasourceUrl?: string): PrismaClient {
  const client = new PrismaClient({
    datasourceUrl: datasourceUrl || process.env.DATABASE_URL || env.DATABASE_URL,
    log:
      env.NODE_ENV === 'development'
        ? [
            { emit: 'event', level: 'query' },
            { emit: 'stdout', level: 'error' },
            { emit: 'stdout', level: 'warn' },
          ]
        : [{ emit: 'stdout', level: 'error' }],
  });

  if (env.NODE_ENV === 'development') {
    (client as unknown as { $on: (event: string, cb: (e: { query: string; duration: number }) => void) => void }).$on(
      'query',
      (e) => {
        logger.debug({ query: e.query, durationMs: e.duration }, 'Database query executed');
      }
    );
  }

  const extended = client.$extends({
    query: {
      $allModels: {
        async $allOperations({ operation, args, query }) {
          if (!isReadOnlyPrismaOperation(operation)) {
            return query(args);
          }
          return withReadRetry(operation, () => query(args), {
            maxRetries: 2,
            baseDelayMs: 150,
          });
        },
      },
    },
  });

  return extended as unknown as PrismaClient;
}

const defaultPrisma = globalThis.__globalPrismaClient ?? createPrismaClient();
globalThis.__globalPrismaClient = defaultPrisma;

let activePrisma = defaultPrisma;

export function setPrismaClient(client: PrismaClient): void {
  activePrisma = client;
  globalThis.__globalPrismaClient = client;
}

export const prisma: PrismaClient = new Proxy(defaultPrisma, {
  get(_target, prop, receiver) {
    return Reflect.get(activePrisma, prop, receiver);
  },
  set(_target, prop, value, receiver) {
    return Reflect.set(activePrisma, prop, value, receiver);
  },
  has(_target, prop) {
    return Reflect.has(activePrisma, prop);
  },
  getOwnPropertyDescriptor(_target, prop) {
    return Reflect.getOwnPropertyDescriptor(activePrisma, prop);
  },
});
