import type { SupabaseClient } from '@supabase/supabase-js';
import type { BlockRepository, BlockResult } from './types';

type BlockRejection = Extract<BlockResult, { status: 'rejected' }>['reason'];

// DB の失敗のコード（P0001 の message、supabase/schemas/50_blocks.sql）を、画面の断る理由に変える（docs/13 の4-1）。
// 表にないコードは例外
const REJECTIONS: Record<string, BlockRejection> = {
  // ログインし直せば直る（未ログイン・停止中）
  auth_required: 'notLoggedIn',
  not_allowed: 'notLoggedIn',
  user_not_found: 'notFound',
  // ID の形でない値は、いない相手と同じにする
  '22P02': 'notFound',
  invalid_argument: 'self',
};

function codeOf(error: { code?: string; message: string }) {
  if (error.code === '22P02') return '22P02';
  return error.code === 'P0001' ? error.message : '';
}

/**
 * ブロックの窓口の Supabase の実装（block_user・unblock_user と blocks の RLS、docs/06の6-5・5-3）。
 * blocks は本人のブロックしか読めないため、相手が自分をブロックしているかは分からない。
 */
export function createSupabaseBlockRepository(client: SupabaseClient): BlockRepository {
  const myUserId = async () => {
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    return data.session?.user.id ?? null;
  };

  const run = async (name: 'block_user' | 'unblock_user', userId: string): Promise<BlockResult> => {
    const { error } = await client.rpc(name, { p_user_id: userId });
    if (!error) return { status: 'done' };
    const reason = REJECTIONS[codeOf(error)];
    if (reason) return { status: 'rejected', reason };
    throw error;
  };

  return {
    // 相手が退会したかは調べない。退会した相手の画面では、呼び出し側が操作を出さない
    getBlockState: async (userId) => {
      const me = await myUserId();
      if (me === null || me === userId) return null;
      const { data, error } = await client
        .from('blocks')
        .select('blocked_id')
        .eq('blocker_id', me)
        .eq('blocked_id', userId)
        .maybeSingle();
      if (error) {
        // ID の形でない値は、いない相手と同じにする
        if (error.code === '22P02') return null;
        throw error;
      }
      return { blockedByMe: data !== null };
    },
    block: (userId) => run('block_user', userId),
    unblock: (userId) => run('unblock_user', userId),
  };
}
