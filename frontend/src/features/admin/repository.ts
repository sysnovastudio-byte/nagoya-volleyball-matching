import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseAdminRepository } from './supabaseAdminRepository';
import type { AdminRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: AdminRepository = {
  getAccess: notConnected,
  listReports: notConnected,
  getReport: notConnected,
  updateReportStatus: notConnected,
  hideReportedEvent: notConnected,
  searchUsers: notConnected,
  getUser: notConnected,
  suspendUser: notConnected,
  unsuspendUser: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): AdminRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devAdminRepository,
    );
    return {
      getAccess: async () => (await repository()).getAccess(),
      listReports: async (status) => (await repository()).listReports(status),
      getReport: async (reportId) => (await repository()).getReport(reportId),
      updateReportStatus: async (reportId, input) =>
        (await repository()).updateReportStatus(reportId, input),
      hideReportedEvent: async (reportId, input) =>
        (await repository()).hideReportedEvent(reportId, input),
      searchUsers: async (nickname) => (await repository()).searchUsers(nickname),
      getUser: async (userId) => (await repository()).getUser(userId),
      suspendUser: async (userId, input) => (await repository()).suspendUser(userId, input),
      unsuspendUser: async (userId, input) => (await repository()).unsuspendUser(userId, input),
    };
  }
  return supabase ? createSupabaseAdminRepository(supabase) : notConnectedRepository;
}

export const adminRepository = createRepository();
