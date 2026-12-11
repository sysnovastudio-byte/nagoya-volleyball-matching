import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseAccountRepository } from './supabaseAccountRepository';
import type { AccountRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: AccountRepository = {
  getWithdrawalCheck: notConnected,
  withdraw: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): AccountRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devAccountRepository,
    );
    return {
      getWithdrawalCheck: async () => (await repository()).getWithdrawalCheck(),
      withdraw: async (input) => (await repository()).withdraw(input),
    };
  }
  return supabase ? createSupabaseAccountRepository(supabase) : notConnectedRepository;
}

export const accountRepository = createRepository();
