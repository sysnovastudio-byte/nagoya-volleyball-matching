import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseApplicationRepository } from './supabaseApplicationRepository';
import type { ApplicationRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: ApplicationRepository = {
  applyToEvent: notConnected,
  approveApplication: notConnected,
  rejectApplication: notConnected,
  revokeApproval: notConnected,
  cancelParticipation: notConnected,
  retractApplication: notConnected,
  hideParticipation: notConnected,
  listApplicants: notConnected,
  getMyParticipations: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): ApplicationRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devApplicationRepository,
    );
    return {
      applyToEvent: async (eventId) => (await repository()).applyToEvent(eventId),
      approveApplication: async (id, options) =>
        (await repository()).approveApplication(id, options),
      rejectApplication: async (id) => (await repository()).rejectApplication(id),
      revokeApproval: async (id, reason) => (await repository()).revokeApproval(id, reason),
      cancelParticipation: async (id) => (await repository()).cancelParticipation(id),
      retractApplication: async (id) => (await repository()).retractApplication(id),
      hideParticipation: async (id) => (await repository()).hideParticipation(id),
      listApplicants: async (eventId) => (await repository()).listApplicants(eventId),
      getMyParticipations: async () => (await repository()).getMyParticipations(),
    };
  }
  return supabase ? createSupabaseApplicationRepository(supabase) : notConnectedRepository;
}

export const applicationRepository = createRepository();
