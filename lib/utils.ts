import { clsx, type ClassValue } from 'clsx';
import { twMerge } from 'tailwind-merge';

export function cn(...inputs: ClassValue[]): string {
  return twMerge(clsx(inputs));
}

/**
 * Generates an enterprise-grade resilient order number fallback.
 * Eliminates serverless cold-start duplicates by combining base-36 timestamp with cryptographic randomness.
 */
export function generateOrderNumber(prefix?: string): string {
  const effectivePrefix = prefix ?? (typeof process !== 'undefined' && process.env?.ORDER_NUMBER_PREFIX ? process.env.ORDER_NUMBER_PREFIX : '');
  const timestamp = Date.now().toString(36).toUpperCase();
  
  let randomPart = '';
  if (typeof globalThis.crypto !== 'undefined' && typeof globalThis.crypto.getRandomValues === 'function') {
    const buf = new Uint8Array(3);
    globalThis.crypto.getRandomValues(buf);
    randomPart = Array.from(buf).map((b) => b.toString(16).padStart(2, '0')).join('').toUpperCase();
  } else {
    randomPart = Math.random().toString(36).substring(2, 8).toUpperCase();
  }

  return `${effectivePrefix}FB-${timestamp}-${randomPart}`;
}

export function formatDateTime(date: Date | string | number): string {
  const d = typeof date === 'string' || typeof date === 'number' ? new Date(date) : date;
  return new Intl.DateTimeFormat('ru-RU', {
    dateStyle: 'medium',
    timeStyle: 'short',
  }).format(d);
}

export function formatVolume(m3: number): string {
  return `${m3.toFixed(3)} м³`;
}

export function formatWeight(kg: number): string {
  return `${kg.toFixed(2)} кг`;
}
