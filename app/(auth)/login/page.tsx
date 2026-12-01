'use client';

import * as React from 'react';
import Link from 'next/link';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Button } from '@/components/ui/button';
import { PhoneInput } from '@/components/ui/phone-input';

export default function LoginPage() {
  const [error, setError] = React.useState<string | null>(null);
  const [isPending, setIsPending] = React.useState(false);

  async function handleSubmit(e: React.FormEvent<HTMLFormElement>) {
    e.preventDefault();
    setError(null);
    setIsPending(true);

    try {
      const formData = new FormData(e.currentTarget);
      const login = formData.get('login')?.toString() || '';
      const password = formData.get('password')?.toString() || '';

      const res = await fetch('/api/auth/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ login, password }),
      });

      const data = (await res.json().catch(() => ({}))) as {
        success?: boolean;
        redirectPath?: string;
        error?: string;
      };

      if (!res.ok || !data.success) {
        setError(data.error || 'Ошибка авторизации');
        setIsPending(false);
        return;
      }

      window.location.assign(data.redirectPath || '/dashboard');
    } catch {
      setError('Не удалось подключиться к серверу. Попробуйте ещё раз.');
      setIsPending(false);
    }
  }

  return (
    <div>
      <div className="mb-6">
        <h2 className="text-xl font-bold text-slate-900 tracking-tight">Вход в личный кабинет</h2>
        <p className="text-sm text-slate-500 mt-1">
          Введите ваш номер Telegram для доступа к заявкам
        </p>
      </div>

      {error && (
        <div className="mb-4 p-3 rounded-lg bg-red-50 border border-red-200 text-xs font-medium text-red-700">
          {error}
        </div>
      )}

      <form onSubmit={handleSubmit} className="space-y-4">
        <div>
          <PhoneInput
            id="login"
            name="login"
            label="Номер Telegram"
            required
          />
        </div>

        <div>
          <div className="flex items-center justify-between">
            <Label htmlFor="password" required>
              Пароль
            </Label>
          </div>
          <Input
            id="password"
            name="password"
            type="password"
            placeholder="••••••••"
            autoComplete="current-password"
            required
          />
        </div>

        <Button type="submit" variant="primary" className="w-full mt-2" isLoading={isPending}>
          Войти в кабинет
        </Button>
      </form>

      <div className="mt-6 pt-6 border-t border-slate-200 text-center text-xs text-slate-600">
        Впервые в AliBros Logistics?{' '}
        <Link href="/register" className="font-semibold text-brand-600 hover:text-brand-700">
          Зарегистрировать компанию
        </Link>
      </div>
    </div>
  );
}
