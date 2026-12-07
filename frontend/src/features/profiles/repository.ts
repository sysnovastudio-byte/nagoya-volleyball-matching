import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseProfileRepository } from './supabaseProfileRepository';
import type { ProfileRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: ProfileRepository = {
  getProfiles: notConnected,
  getMyProfile: notConnected,
  saveProfile: notConnected,
};

/** 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。 */
function createRepository(): ProfileRepository {
  // 本番用のビルドで読み込みごと消えるよう、条件はこの場に直接書く（別のファイルの定数にすると残る）
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devProfileRepository,
    );
    return {
      getProfiles: async (userIds) => (await repository()).getProfiles(userIds),
      getMyProfile: async () => (await repository()).getMyProfile(),
      saveProfile: async (input) => (await repository()).saveProfile(input),
    };
  }
  return supabase ? createSupabaseProfileRepository(supabase) : notConnectedRepository;
}

export const profileRepository = createRepository();
