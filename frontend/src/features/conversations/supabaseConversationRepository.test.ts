import type { SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseConversationRepository } from './supabaseConversationRepository';

type Rpc = (name: string, args: Record<string, unknown>) => { data?: unknown; error?: unknown };

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(rpc: Rpc, { signedIn = true, messages = [] as unknown[] } = {}) {
  const query = {
    select: () => query,
    eq: () => query,
    order: () => query,
    range: () => Promise.resolve({ data: messages, error: null }),
  };
  return {
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: signedIn ? { user: { id: 'me' } } : null },
          error: null,
        }),
    },
    rpc: (name: string, args: Record<string, unknown> = {}) => {
      const { data = null, error = null } = rpc(name, args);
      return Promise.resolve({ data, error });
    },
    from: () => query,
  } as unknown as SupabaseClient;
}

const rejectWith =
  (message: string, code = 'P0001') =>
  () => ({ error: { code, message } });

const row = {
  conversation_id: 'c1',
  role: 'inquirer',
  partner_id: 'host',
  partner_nickname: 'ホスト',
  partner_is_withdrawn: false,
  event_id: 'e1',
  is_hidden: false,
  title: '練習会',
  starts_at: '2026-12-20T10:00:00Z',
  ends_at: '2026-12-20T12:00:00Z',
  last_message_at: null,
  sendable_until: '2026-12-27T12:00:00Z',
  within_send_period: true,
  has_unread: true,
};

describe('createSupabaseConversationRepository', () => {
  it.each([
    ['cannot_send', 'P0001', 'notAllowed'],
    ['rate_limited', 'P0001', 'rateLimited'],
    ['profile_required', 'P0001', 'profileRequired'],
    ['auth_required', 'P0001', 'notLoggedIn'],
    ['invalid input syntax for type uuid', '22P02', 'notAllowed'],
  ])('開始：DB の %s を画面の理由 %s に変える', async (message, code, reason) => {
    const repository = createSupabaseConversationRepository(fakeClient(rejectWith(message, code)));
    await expect(repository.startConversation('e1')).resolves.toEqual({
      status: 'rejected',
      reason,
    });
    await expect(repository.startConversationWithApplicant('a1')).resolves.toEqual({
      status: 'rejected',
      reason,
    });
  });

  it('開始：募集からは p_event_id、応募者からは p_participant_id を渡す', async () => {
    const rpc = vi.fn<Rpc>(() => ({ data: 'c1' }));
    const repository = createSupabaseConversationRepository(fakeClient(rpc));
    await expect(repository.startConversation('e1')).resolves.toEqual({
      status: 'opened',
      conversationId: 'c1',
    });
    await repository.startConversationWithApplicant('a1');
    expect(rpc).toHaveBeenCalledWith('start_conversation', { p_event_id: 'e1' });
    expect(rpc).toHaveBeenCalledWith('start_conversation', { p_participant_id: 'a1' });
  });

  it.each([
    ['cannot_send', 'notAllowed'],
    ['rate_limited', 'rateLimited'],
    ['invalid_body', 'invalid'],
    ['profile_required', 'profileRequired'],
    ['not_allowed', 'notLoggedIn'],
  ])('送信：DB の %s を画面の理由 %s に変える', async (message, reason) => {
    const repository = createSupabaseConversationRepository(fakeClient(rejectWith(message)));
    await expect(
      repository.send({ conversationId: 'c1', body: 'こんにちは', clientRequestId: 'r1' }),
    ).resolves.toEqual({ status: 'rejected', reason });
  });

  it('送信：表にない失敗は例外にする', async () => {
    const repository = createSupabaseConversationRepository(
      fakeClient(rejectWith('invalid_argument')),
    );
    await expect(
      repository.send({ conversationId: 'c1', body: 'a', clientRequestId: 'r1' }),
    ).rejects.toMatchObject({ message: 'invalid_argument' });
  });

  it('会話：自分の送信かは送信者の ID で決め、ID は画面に渡さない。非表示の募集は日時だけ', async () => {
    const repository = createSupabaseConversationRepository(
      fakeClient(() => ({ data: [{ ...row, is_hidden: true, event_id: null, title: null }] }), {
        messages: [
          { id: 'm1', seq: 1, sender_id: 'me', body: 'a', created_at: '2026-12-10T00:00:00Z' },
          { id: 'm2', seq: 2, sender_id: 'host', body: 'b', created_at: '2026-12-10T00:01:00Z' },
        ],
      }),
    );
    const detail = await repository.getMessages('c1');
    expect(detail?.messages.map((message) => message.isMine)).toEqual([true, false]);
    expect(detail?.messages[0]).not.toHaveProperty('sender_id');
    expect(detail?.conversation.event).toEqual({
      hidden: true,
      startsAt: row.starts_at,
      endsAt: row.ends_at,
    });
    expect(detail?.conversation.partner).toEqual({
      userId: 'host',
      isWithdrawn: false,
      nickname: 'ホスト',
    });
  });

  it('会話：当事者でない・ID の形でない・未ログインは null。一覧は未ログインで空', async () => {
    expect(
      await createSupabaseConversationRepository(fakeClient(() => ({ data: [] }))).getMessages(
        'c1',
      ),
    ).toBeNull();
    expect(
      await createSupabaseConversationRepository(
        fakeClient(rejectWith('invalid input syntax', '22P02')),
      ).getMessages('x'),
    ).toBeNull();
    const signedOut = createSupabaseConversationRepository(
      fakeClient(() => ({ data: [row] }), { signedIn: false }),
    );
    expect(await signedOut.getMessages('c1')).toBeNull();
    expect(await signedOut.listMine()).toEqual([]);
  });

  it('一覧：退会した相手は名前を出さない', async () => {
    const repository = createSupabaseConversationRepository(
      fakeClient(() => ({ data: [{ ...row, partner_is_withdrawn: true }] })),
    );
    const [summary] = await repository.listMine();
    expect(summary?.partner).toEqual({ userId: 'host', isWithdrawn: true });
    expect(summary?.hasUnread).toBe(true);
  });
});
