import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseEventRepository } from './supabaseEventRepository';
import type { EventRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: EventRepository = {
  listEvents: notConnected,
  getEvent: notConnected,
  getLocation: notConnected,
  createEvent: notConnected,
  getMyEvents: notConnected,
  cancelEvent: notConnected,
  hideMyEvent: notConnected,
  hasHostedEvents: notConnected,
  refreshPhotoUrl: () => Promise.resolve(null),
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を動的に読み込む。それ以外は Supabase。
 * 本番用のビルドでは import.meta.env.DEV が false に置き換わり、読み込みごと取り除かれる。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 * 取り除かれたことは npm run check:dist で確かめる。
 */
function createRepository(): EventRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devEventRepository,
    );
    return {
      listEvents: async (query) => (await repository()).listEvents(query),
      getEvent: async (id) => (await repository()).getEvent(id),
      getLocation: async (eventId) => (await repository()).getLocation(eventId),
      createEvent: async (input) => (await repository()).createEvent(input),
      getMyEvents: async () => (await repository()).getMyEvents(),
      cancelEvent: async (eventId) => (await repository()).cancelEvent(eventId),
      hideMyEvent: async (eventId) => (await repository()).hideMyEvent(eventId),
      hasHostedEvents: async () => (await repository()).hasHostedEvents(),
      refreshPhotoUrl: async (url) => (await repository()).refreshPhotoUrl(url),
    };
  }
  return supabase ? createSupabaseEventRepository(supabase) : notConnectedRepository;
}

export const eventRepository = createRepository();
