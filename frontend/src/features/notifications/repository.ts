import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseNotificationRepository } from './supabaseNotificationRepository';
import type { NotificationRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: NotificationRepository = {
  listMine: notConnected,
  countUnread: notConnected,
  markRead: notConnected,
  deleteMine: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): NotificationRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devNotificationRepository,
    );
    return {
      listMine: async () => (await repository()).listMine(),
      countUnread: async () => (await repository()).countUnread(),
      markRead: async (ids) => (await repository()).markRead(ids),
      deleteMine: async (id) => (await repository()).deleteMine(id),
    };
  }
  return supabase ? createSupabaseNotificationRepository(supabase) : notConnectedRepository;
}

export const notificationRepository = createRepository();
