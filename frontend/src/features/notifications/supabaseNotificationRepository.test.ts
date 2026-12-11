import type { SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseNotificationRepository } from './supabaseNotificationRepository';

type Rpc = (name: string, args?: Record<string, unknown>) => { data?: unknown; error?: unknown };

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(rpc: Rpc, { signedIn = true } = {}) {
  return {
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: signedIn ? { user: { id: 'me' } } : null },
          error: null,
        }),
    },
    rpc: (name: string, args?: Record<string, unknown>) => {
      const { data = null, error = null } = rpc(name, args);
      return Promise.resolve({ data, error });
    },
  } as unknown as SupabaseClient;
}

const row = (id: string, extra: Record<string, unknown> = {}) => ({
  id,
  type: 'application_received',
  event_id: 'e1',
  is_hidden: false,
  title: '練習会',
  starts_at: '2026-12-20T10:00:00Z',
  ends_at: '2026-12-20T12:00:00Z',
  participant_id: 'p1',
  applicant_user_id: 'u1',
  applicant_nickname: 'そら',
  applicant_age_group: '20s',
  applicant_is_withdrawn: false,
  is_read: false,
  created_at: '2026-12-10T10:00:00Z',
  ...extra,
});

describe('createSupabaseNotificationRepository', () => {
  it('一覧：行を画面の形に変える。非表示の募集は開催日時だけ、退会した人は名前なし', async () => {
    const rows = [
      row('n1'),
      row('n2', {
        type: 'event_hidden',
        event_id: null,
        is_hidden: true,
        title: null,
        applicant_user_id: null,
        applicant_nickname: null,
        applicant_is_withdrawn: null,
        is_read: true,
      }),
      row('n3', { applicant_nickname: null, applicant_is_withdrawn: true }),
    ];
    const repository = createSupabaseNotificationRepository(fakeClient(() => ({ data: rows })));
    const [first, hidden, withdrawn] = await repository.listMine();
    expect(first).toEqual({
      id: 'n1',
      type: 'application_received',
      event: {
        hidden: false,
        id: 'e1',
        title: '練習会',
        startsAt: '2026-12-20T10:00:00Z',
        endsAt: '2026-12-20T12:00:00Z',
      },
      applicant: { userId: 'u1', isWithdrawn: false, nickname: 'そら' },
      createdAt: '2026-12-10T10:00:00Z',
      read: false,
    });
    expect(hidden).toMatchObject({
      event: { hidden: true, startsAt: '2026-12-20T10:00:00Z', endsAt: '2026-12-20T12:00:00Z' },
      applicant: null,
      read: true,
    });
    expect(hidden?.event).not.toHaveProperty('id');
    expect(withdrawn?.applicant).toEqual({ userId: 'u1', isWithdrawn: true });
  });

  it('一覧：50件ずつ、足りなくなるまで読む', async () => {
    const rpc = vi.fn<Rpc>((_, args) => ({
      data: Array.from({ length: args?.p_offset === 0 ? 50 : 3 }, (_, i) => row(`n${i}`)),
    }));
    const repository = createSupabaseNotificationRepository(fakeClient(rpc));
    expect(await repository.listMine()).toHaveLength(53);
    expect(rpc).toHaveBeenNthCalledWith(1, 'get_my_notifications', { p_limit: 50, p_offset: 0 });
    expect(rpc).toHaveBeenNthCalledWith(2, 'get_my_notifications', { p_limit: 50, p_offset: 50 });
  });

  it('未ログイン・停止中は、空の一覧と0件', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const signedOut = createSupabaseNotificationRepository(fakeClient(rpc, { signedIn: false }));
    expect(await signedOut.listMine()).toEqual([]);
    expect(await signedOut.countUnread()).toBe(0);
    expect(rpc).not.toHaveBeenCalled();

    const suspended = createSupabaseNotificationRepository(
      fakeClient(() => ({ error: { code: 'P0001', message: 'not_allowed' } })),
    );
    expect(await suspended.listMine()).toEqual([]);
    expect(await suspended.countUnread()).toBe(0);
  });

  it('未読の数を返す。ほかの失敗は例外', async () => {
    const repository = createSupabaseNotificationRepository(fakeClient(() => ({ data: 2 })));
    expect(await repository.countUnread()).toBe(2);
    const failing = createSupabaseNotificationRepository(
      fakeClient(() => ({ error: { code: '08006', message: 'connection' } })),
    );
    await expect(failing.countUnread()).rejects.toMatchObject({ message: 'connection' });
  });

  it('既読：未読があるときだけ mark_notifications_read を呼ぶ', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const repository = createSupabaseNotificationRepository(fakeClient(rpc));
    await repository.markRead([]);
    expect(rpc).not.toHaveBeenCalled();
    await repository.markRead(['n1']);
    expect(rpc).toHaveBeenCalledWith('mark_notifications_read', undefined);
  });

  it('削除：ない通知・ID の形でない値は notFound、表にないコードは例外', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    await expect(
      createSupabaseNotificationRepository(fakeClient(rpc)).deleteMine('n1'),
    ).resolves.toEqual({ status: 'deleted' });
    expect(rpc).toHaveBeenCalledWith('delete_notification', { p_notification_id: 'n1' });

    for (const error of [
      { code: 'P0001', message: 'notification_not_found' },
      { code: '22P02', message: 'invalid input syntax' },
    ]) {
      await expect(
        createSupabaseNotificationRepository(fakeClient(() => ({ error }))).deleteMine('x'),
      ).resolves.toEqual({ status: 'notFound' });
    }
    await expect(
      createSupabaseNotificationRepository(
        fakeClient(() => ({ error: { code: 'P0001', message: 'not_allowed' } })),
      ).deleteMine('n1'),
    ).rejects.toMatchObject({ message: 'not_allowed' });
  });
});
