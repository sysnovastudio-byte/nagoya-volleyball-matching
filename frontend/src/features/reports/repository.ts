import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseReportRepository } from './supabaseReportRepository';
import type { ReportRepository } from './types';

const notConnected = () => Promise.reject(new Error('データの取得先に接続していません。'));

/** Supabase の URL とキーがない場合の実装。 */
const notConnectedRepository: ReportRepository = {
  getReportTarget: notConnected,
  submitReport: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、ダミーデータの実装を読み込む。それ以外は Supabase。
 * 条件はこの場に直接書く（別のファイルの定数にすると、本番用のビルドに残る）。
 */
function createRepository(): ReportRepository {
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devReportRepository,
    );
    return {
      getReportTarget: async (kind, targetId) =>
        (await repository()).getReportTarget(kind, targetId),
      submitReport: async (input) => (await repository()).submitReport(input),
    };
  }
  return supabase ? createSupabaseReportRepository(supabase) : notConnectedRepository;
}

export const reportRepository = createRepository();
