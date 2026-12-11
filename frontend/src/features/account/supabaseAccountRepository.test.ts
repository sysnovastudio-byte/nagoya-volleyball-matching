import { FunctionsHttpError, type SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseAccountRepository } from './supabaseAccountRepository';

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient({
  rpc = { data: null as unknown, error: null as unknown },
  invoke = { data: null as unknown, error: null as unknown },
} = {}) {
  const signOut = vi.fn(() => Promise.resolve({ error: null }));
  const client = {
    rpc: () => Promise.resolve(rpc),
    functions: { invoke: vi.fn(() => Promise.resolve(invoke)) },
    auth: { signOut },
  };
  return { client: client as unknown as SupabaseClient, invoke: client.functions.invoke, signOut };
}

/** Edge Function が HTTP の失敗を返したときの error。 */
const httpError = (status: number, body: Record<string, unknown>) =>
  new FunctionsHttpError(new Response(JSON.stringify(body), { status }));

describe('createSupabaseAccountRepository：事前確認', () => {
  it('退会できるときは、取り消す件数を返す', async () => {
    const { client } = fakeClient({
      rpc: {
        data: { status: 'available', approved_participations: 1, pending_applications: 2 },
        error: null,
      },
    });
    await expect(createSupabaseAccountRepository(client).getWithdrawalCheck()).resolves.toEqual({
      status: 'available',
      impact: { approvedParticipations: 1, pendingApplications: 2 },
    });
  });

  it('開催前の募集の主催者は、その募集を返す', async () => {
    const event = {
      id: 'e1',
      title: '練習会',
      starts_at: '2026-12-20T10:00:00Z',
      ends_at: '2026-12-20T12:00:00Z',
    };
    const { client } = fakeClient({
      rpc: { data: { status: 'hosting_upcoming', events: [event] }, error: null },
    });
    await expect(createSupabaseAccountRepository(client).getWithdrawalCheck()).resolves.toEqual({
      status: 'hostingUpcoming',
      events: [
        {
          id: 'e1',
          title: '練習会',
          startsAt: '2026-12-20T10:00:00Z',
          endsAt: '2026-12-20T12:00:00Z',
        },
      ],
    });
  });

  it('管理者・停止中はそのまま、未ログイン・退会の手続き中は notLoggedIn', async () => {
    const admin = fakeClient({
      rpc: { data: { status: 'unavailable', reason: 'admin' }, error: null },
    });
    await expect(
      createSupabaseAccountRepository(admin.client).getWithdrawalCheck(),
    ).resolves.toEqual({ status: 'unavailable', reason: 'admin' });
    for (const message of ['auth_required', 'not_allowed']) {
      const { client } = fakeClient({ rpc: { data: null, error: { code: 'P0001', message } } });
      await expect(createSupabaseAccountRepository(client).getWithdrawalCheck()).resolves.toEqual({
        status: 'unavailable',
        reason: 'notLoggedIn',
      });
    }
  });
});

describe('createSupabaseAccountRepository：退会', () => {
  it('パスワードを Edge Function に渡し、退会したらこの端末のログインを消す', async () => {
    const { client, invoke, signOut } = fakeClient({
      invoke: { data: { status: 'withdrawn' }, error: null },
    });
    await expect(
      createSupabaseAccountRepository(client).withdraw({ password: 'secret-pass' }),
    ).resolves.toEqual({ status: 'withdrawn' });
    expect(invoke).toHaveBeenCalledWith('withdraw-account', { body: { password: 'secret-pass' } });
    expect(signOut).toHaveBeenCalledWith({ scope: 'local' });
  });

  it.each([
    [401, 'wrong_password', 'wrongPassword'],
    [409, 'hosting_upcoming_events', 'hostingUpcoming'],
    [403, 'not_allowed', 'notAllowed'],
    [401, 'auth_required', 'notAllowed'],
  ])('HTTP %i の %s を画面の理由 %s に変え、ログインを消さない', async (status, error, reason) => {
    const { client, signOut } = fakeClient({
      invoke: { data: null, error: httpError(status, { error }) },
    });
    await expect(
      createSupabaseAccountRepository(client).withdraw({ password: 'x' }),
    ).resolves.toEqual({ status: 'rejected', reason });
    expect(signOut).not.toHaveBeenCalled();
  });

  it('表にない失敗は例外にする', async () => {
    const { client } = fakeClient({
      invoke: { data: null, error: httpError(500, { error: 'withdrawal_failed' }) },
    });
    await expect(
      createSupabaseAccountRepository(client).withdraw({ password: 'x' }),
    ).rejects.toBeInstanceOf(FunctionsHttpError);
  });
});
