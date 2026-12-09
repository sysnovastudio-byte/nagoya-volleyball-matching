import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseBlockRepository } from './supabaseBlockRepository';
import type { BlockRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: BlockRepository = {
  getBlockState: notConnected,
  block: notConnected,
  unblock: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): BlockRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devBlockRepository,
    );
    return {
      getBlockState: async (userId) => (await repository()).getBlockState(userId),
      block: async (userId) => (await repository()).block(userId),
      unblock: async (userId) => (await repository()).unblock(userId),
    };
  }
  return supabase ? createSupabaseBlockRepository(supabase) : notConnectedRepository;
}

export const blockRepository = createRepository();
