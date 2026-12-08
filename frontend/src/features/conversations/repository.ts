import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseConversationRepository } from './supabaseConversationRepository';
import type { ConversationRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: ConversationRepository = {
  startConversation: notConnected,
  startConversationWithApplicant: notConnected,
  listMine: notConnected,
  getMessages: notConnected,
  send: notConnected,
  markRead: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): ConversationRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devConversationRepository,
    );
    return {
      startConversation: async (eventId) => (await repository()).startConversation(eventId),
      startConversationWithApplicant: async (applicationId) =>
        (await repository()).startConversationWithApplicant(applicationId),
      listMine: async () => (await repository()).listMine(),
      getMessages: async (id) => (await repository()).getMessages(id),
      send: async (input) => (await repository()).send(input),
      markRead: async (id, seq) => (await repository()).markRead(id, seq),
    };
  }
  return supabase ? createSupabaseConversationRepository(supabase) : notConnectedRepository;
}

export const conversationRepository = createRepository();
