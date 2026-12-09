import type { SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseBlockRepository } from './supabaseBlockRepository';

type Rpc = (name: string, args: Record<string, unknown>) => { error?: unknown };
type Row = { data: unknown; error: unknown };

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(
  rpc: Rpc,
  { signedIn = true, row = { data: null, error: null } }: { signedIn?: boolean; row?: Row } = {},
) {
  const filters: [string, unknown][] = [];
  const query = {
    select: () => query,
    eq: (column: string, value: unknown) => {
      filters.push([column, value]);
      return query;
    },
    maybeSingle: () => Promise.resolve(row),
  };
  const client = {
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: signedIn ? { user: { id: 'me' } } : null },
          error: null,
        }),
    },
    rpc: (name: string, args: Record<string, unknown>) =>
      Promise.resolve({ data: null, error: rpc(name, args).error ?? null }),
    from: vi.fn(() => query),
  };
  return { client: client as unknown as SupabaseClient, from: client.from, filters };
}

describe('createSupabaseBlockRepository', () => {
  it('ブロック・解除：相手の ID を p_user_id で渡す', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const repository = createSupabaseBlockRepository(fakeClient(rpc).client);
    await expect(repository.block('other')).resolves.toEqual({ status: 'done' });
    await expect(repository.unblock('other')).resolves.toEqual({ status: 'done' });
    expect(rpc).toHaveBeenCalledWith('block_user', { p_user_id: 'other' });
    expect(rpc).toHaveBeenCalledWith('unblock_user', { p_user_id: 'other' });
  });

  it.each([
    ['auth_required', 'P0001', 'notLoggedIn'],
    ['not_allowed', 'P0001', 'notLoggedIn'],
    ['user_not_found', 'P0001', 'notFound'],
    ['invalid input syntax for type uuid', '22P02', 'notFound'],
    ['invalid_argument', 'P0001', 'self'],
  ])('DB の %s を画面の理由 %s に変える', async (message, code, reason) => {
    const repository = createSupabaseBlockRepository(
      fakeClient(() => ({ error: { code, message } })).client,
    );
    await expect(repository.block('other')).resolves.toEqual({ status: 'rejected', reason });
    await expect(repository.unblock('other')).resolves.toEqual({ status: 'rejected', reason });
  });

  it('表にないコードは例外にする', async () => {
    const repository = createSupabaseBlockRepository(
      fakeClient(() => ({ error: { code: 'P0001', message: 'unknown' } })).client,
    );
    await expect(repository.block('other')).rejects.toMatchObject({ message: 'unknown' });
  });

  it('状態：自分のブロックの行があるかで答える', async () => {
    const found = fakeClient(() => ({}), {
      row: { data: { blocked_id: 'other' }, error: null },
    });
    await expect(
      createSupabaseBlockRepository(found.client).getBlockState('other'),
    ).resolves.toEqual({ blockedByMe: true });
    expect(found.from).toHaveBeenCalledWith('blocks');
    expect(found.filters).toEqual([
      ['blocker_id', 'me'],
      ['blocked_id', 'other'],
    ]);

    const none = fakeClient(() => ({}));
    await expect(
      createSupabaseBlockRepository(none.client).getBlockState('other'),
    ).resolves.toEqual({ blockedByMe: false });
  });

  it('状態：未ログイン・自分自身・ID の形でない値は null', async () => {
    const signedOut = fakeClient(() => ({}), { signedIn: false });
    await expect(
      createSupabaseBlockRepository(signedOut.client).getBlockState('other'),
    ).resolves.toBeNull();
    expect(signedOut.from).not.toHaveBeenCalled();

    const self = fakeClient(() => ({}));
    await expect(
      createSupabaseBlockRepository(self.client).getBlockState('me'),
    ).resolves.toBeNull();
    expect(self.from).not.toHaveBeenCalled();

    const invalid = fakeClient(() => ({}), {
      row: { data: null, error: { code: '22P02', message: 'invalid input syntax' } },
    });
    await expect(
      createSupabaseBlockRepository(invalid.client).getBlockState('x'),
    ).resolves.toBeNull();
  });
});
