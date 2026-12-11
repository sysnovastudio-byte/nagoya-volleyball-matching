import type { SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseReportRepository } from './supabaseReportRepository';

type Result = { data?: unknown; error?: unknown };
type Rpc = (name: string, args: Record<string, unknown>) => Result;

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(
  rpc: Rpc,
  { signedIn = true, message = {} }: { signedIn?: boolean; message?: Result } = {},
) {
  const query = {
    select: () => query,
    eq: () => query,
    maybeSingle: () =>
      Promise.resolve({ data: message.data ?? null, error: message.error ?? null }),
  };
  return {
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: signedIn ? { user: { id: 'me' } } : null },
          error: null,
        }),
    },
    rpc: (name: string, args: Record<string, unknown>) => {
      const { data = null, error = null } = rpc(name, args);
      return Promise.resolve({ data, error });
    },
    from: () => query,
  } as unknown as SupabaseClient;
}

const profile = (userId: string, nickname: string | null, isWithdrawn = false) => ({
  user_id: userId,
  nickname,
  is_withdrawn: isWithdrawn,
});

const message = {
  id: 'm1',
  conversation_id: 'c1',
  sender_id: 'other',
  body: 'こんにちは',
  created_at: '2026-12-01T10:00:00Z',
};

describe('createSupabaseReportRepository：送信', () => {
  it('理由の名前を DB の値に変えて submit_report に渡す', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const repository = createSupabaseReportRepository(fakeClient(rpc));
    await expect(
      repository.submitReport({
        kind: 'message',
        targetId: 'm1',
        reason: 'dangerousOrIllegal',
        detail: null,
      }),
    ).resolves.toEqual({ status: 'done' });
    expect(rpc).toHaveBeenCalledWith('submit_report', {
      p_kind: 'message',
      p_target_id: 'm1',
      p_reason: 'dangerous_or_illegal',
      p_detail: null,
    });
  });

  it.each([
    ['auth_required', 'P0001', 'notLoggedIn'],
    ['not_allowed', 'P0001', 'notLoggedIn'],
    ['invalid_argument', 'P0001', 'invalid'],
    ['rate_limited', 'P0001', 'rateLimited'],
    ['already_reported', 'P0001', 'duplicate'],
    ['report_target_not_found', 'P0001', 'notFound'],
    ['invalid input syntax for type uuid', '22P02', 'notFound'],
  ])('DB の %s を画面の理由 %s に変える', async (text, code, reason) => {
    const repository = createSupabaseReportRepository(
      fakeClient(() => ({ error: { code, message: text } })),
    );
    await expect(
      repository.submitReport({ kind: 'user', targetId: 'other', reason: 'other', detail: 'x' }),
    ).resolves.toEqual({ status: 'rejected', reason });
  });

  it('表にないコードは例外にする', async () => {
    const repository = createSupabaseReportRepository(
      fakeClient(() => ({ error: { code: 'P0001', message: 'unknown' } })),
    );
    await expect(
      repository.submitReport({ kind: 'user', targetId: 'other', reason: 'other', detail: null }),
    ).rejects.toMatchObject({ message: 'unknown' });
  });
});

describe('createSupabaseReportRepository：対象', () => {
  it('未ログインは notLoggedIn', async () => {
    const repository = createSupabaseReportRepository(fakeClient(() => ({}), { signedIn: false }));
    await expect(repository.getReportTarget('user', 'other')).resolves.toEqual({
      status: 'rejected',
      reason: 'notLoggedIn',
    });
  });

  it('利用者：ニックネームを示す。自分自身・退会した人・いない人は notFound', async () => {
    const profiles: Record<string, unknown[]> = {
      other: [profile('other', 'そら')],
      gone: [profile('gone', null, true)],
      none: [],
    };
    const repository = createSupabaseReportRepository(
      fakeClient((_, args) => ({ data: profiles[(args.p_user_ids as string[])[0] ?? ''] })),
    );
    await expect(repository.getReportTarget('user', 'other')).resolves.toEqual({
      status: 'ok',
      target: { kind: 'user', id: 'other', nickname: 'そら' },
    });
    for (const id of ['me', 'gone', 'none']) {
      await expect(repository.getReportTarget('user', id)).resolves.toEqual({
        status: 'rejected',
        reason: 'notFound',
      });
    }
  });

  it('募集：題名を示す。自分の募集・非表示・ない募集は notFound', async () => {
    const events: Record<string, unknown[]> = {
      e1: [{ title: '練習会', is_hidden: false, is_host: false }],
      mine: [{ title: '自分の会', is_hidden: false, is_host: true }],
      hidden: [{ title: null, is_hidden: true, is_host: false }],
      none: [],
    };
    const repository = createSupabaseReportRepository(
      fakeClient((_, args) => ({ data: events[args.p_event_id as string] })),
    );
    await expect(repository.getReportTarget('event', 'e1')).resolves.toEqual({
      status: 'ok',
      target: { kind: 'event', id: 'e1', title: '練習会' },
    });
    for (const id of ['mine', 'hidden', 'none']) {
      await expect(repository.getReportTarget('event', id)).resolves.toEqual({
        status: 'rejected',
        reason: 'notFound',
      });
    }
  });

  it('メッセージ：本文と送信者の名前を示す。退会した送信者は null', async () => {
    const withName = createSupabaseReportRepository(
      fakeClient(() => ({ data: [profile('other', 'そら')] }), { message: { data: message } }),
    );
    await expect(withName.getReportTarget('message', 'm1')).resolves.toEqual({
      status: 'ok',
      target: {
        kind: 'message',
        id: 'm1',
        senderNickname: 'そら',
        body: 'こんにちは',
        createdAt: '2026-12-01T10:00:00Z',
        conversationId: 'c1',
      },
    });

    const withdrawn = createSupabaseReportRepository(
      fakeClient(() => ({ data: [profile('other', null, true)] }), { message: { data: message } }),
    );
    await expect(withdrawn.getReportTarget('message', 'm1')).resolves.toMatchObject({
      status: 'ok',
      target: { senderNickname: null },
    });
  });

  it('メッセージ：自分の送信・読めないもの・ID の形でない値は notFound', async () => {
    const cases = [
      { data: { ...message, sender_id: 'me' } },
      { data: null },
      { error: { code: '22P02', message: 'invalid input syntax' } },
    ];
    for (const result of cases) {
      const repository = createSupabaseReportRepository(
        fakeClient(() => ({ data: [] }), { message: result }),
      );
      await expect(repository.getReportTarget('message', 'x')).resolves.toEqual({
        status: 'rejected',
        reason: 'notFound',
      });
    }
  });

  it('停止中など読めない状態は notLoggedIn', async () => {
    const repository = createSupabaseReportRepository(
      fakeClient(() => ({ error: { code: 'P0001', message: 'not_allowed' } })),
    );
    await expect(repository.getReportTarget('user', 'other')).resolves.toEqual({
      status: 'rejected',
      reason: 'notLoggedIn',
    });
  });
});
