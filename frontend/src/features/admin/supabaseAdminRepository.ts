import type { PostgrestError, SupabaseClient } from '@supabase/supabase-js';
import type { ExperienceLevel } from '../profiles/types';
import { DB_REASONS } from '../reports/supabaseReportRepository';
import type { ReportReason, ReportStatus, ReportTargetKind } from '../reports/types';
import type {
  AdminActionResult,
  AdminDenial,
  AdminEventView,
  AdminRead,
  AdminReportDetail,
  AdminReportSummary,
  AdminRepository,
  AdminUserStatus,
  ModerationActionType,
  ReportSnapshot,
  SuspensionImpact,
} from './types';

// DB と画面の値の名前の違い（docs/12 の3章。DB は supabase/schemas/70_reports_admin.sql）
const REASONS = Object.fromEntries(
  Object.entries(DB_REASONS).map(([reason, db]) => [db, reason as ReportReason]),
) as Record<string, ReportReason>;

const DB_STATUSES: Record<ReportStatus, string> = {
  open: 'open',
  inProgress: 'in_progress',
  resolved: 'resolved',
  dismissed: 'dismissed',
};
const STATUSES = Object.fromEntries(
  Object.entries(DB_STATUSES).map(([status, db]) => [db, status as ReportStatus]),
) as Record<string, ReportStatus>;

const ACTIONS: Record<string, ModerationActionType> = {
  suspend: 'suspend',
  unsuspend: 'unsuspend',
  hide_event: 'hideEvent',
  cancel_event_by_suspension: 'cancelEventBySuspension',
};

/** admin_list_reports の1回の上限 */
const PAGE = 50;

interface SummaryJson {
  id: string;
  kind: ReportTargetKind;
  reason: string;
  status: string;
  created_at: string;
  subject_nickname: string | null;
}

interface EventJson {
  id: string;
  title: string;
  starts_at: string;
  ends_at: string;
  description: string | null;
  host_nickname: string | null;
  state: AdminEventView['state'];
  cancels_on_hide: boolean;
}

interface ReportJson extends SummaryJson {
  detail: string | null;
  snapshot: ReportSnapshot;
  handled_at: string | null;
  resolution_note: string | null;
  subject: { user_id: string; nickname: string | null; status: AdminUserStatus };
  event: EventJson | null;
  profile: { nickname: string; experience_level: ExperienceLevel; bio: string | null } | null;
}

interface ImpactJson {
  cancelled_participations: number;
  retracted_applications: number;
  cancelled_events: number;
}

interface UserJson {
  user_id: string;
  nickname: string | null;
  status: AdminUserStatus;
  actions: {
    id: string | number;
    action: string;
    reason_code: string | null;
    reason_note: string | null;
    created_at: string;
    event_title: string | null;
  }[];
  suspension_impact: ImpactJson | null;
}

type DbError = PostgrestError;

/** 管理者でない・多要素認証が済んでいない。require_admin（supabase/schemas/03_common.sql）のコード */
function denialOf(error: DbError): AdminDenial | null {
  if (error.code !== 'P0001') return null;
  if (error.message === 'mfa_required') return 'mfaRequired';
  if (error.message === 'auth_required' || error.message === 'not_allowed') return 'forbidden';
  return null;
}

/** 操作の失敗を、画面の結果に変える。表にないコードは例外 */
function actionResult(error: DbError): Exclude<AdminActionResult, { status: 'done' }> {
  const denial = denialOf(error);
  if (denial) return { status: 'denied', reason: denial };
  if (error.code === '22P02') return { status: 'rejected', reason: 'notFound' };
  if (error.code === 'P0001') {
    if (error.message === 'report_not_found' || error.message === 'user_not_found')
      return { status: 'rejected', reason: 'notFound' };
    if (error.message === 'invalid_status') return { status: 'rejected', reason: 'invalidState' };
    if (error.message === 'invalid_argument') return { status: 'rejected', reason: 'invalid' };
  }
  throw error;
}

const toSummary = (row: SummaryJson): AdminReportSummary => ({
  id: row.id,
  kind: row.kind,
  reason: REASONS[row.reason] ?? 'other',
  status: STATUSES[row.status] ?? 'open',
  createdAt: row.created_at,
  subjectNickname: row.subject_nickname,
});

const toImpact = (row: ImpactJson): SuspensionImpact => ({
  cancelledParticipations: row.cancelled_participations,
  retractedApplications: row.retracted_applications,
  cancelledEvents: row.cancelled_events,
});

function toDetail(row: ReportJson): AdminReportDetail {
  return {
    ...toSummary(row),
    detail: row.detail,
    snapshot: row.snapshot,
    handledAt: row.handled_at,
    resolutionNote: row.resolution_note,
    subject: {
      userId: row.subject.user_id,
      nickname: row.subject.nickname,
      status: row.subject.status,
    },
    event: row.event && {
      id: row.event.id,
      title: row.event.title,
      startsAt: row.event.starts_at,
      endsAt: row.event.ends_at,
      description: row.event.description,
      hostNickname: row.event.host_nickname,
      state: row.event.state,
      cancelsOnHide: row.event.cancels_on_hide,
    },
    profile: row.profile && {
      nickname: row.profile.nickname,
      experienceLevel: row.profile.experience_level,
      bio: row.profile.bio,
    },
  };
}

/**
 * 管理の窓口の Supabase の実装（docs/06の6-5の admin_*）。管理者であること・aal2 は、関数が毎回確かめる。
 * getAccess は画面の出し分けのためだけに、自分の users の行とセッションの aal を読む。
 */
export function createSupabaseAdminRepository(client: SupabaseClient): AdminRepository {
  /** 読み取りの関数を呼ぶ。断られたら denied、ID の形でない値は notFoundValue */
  const read = async <T>(
    name: string,
    args: Record<string, unknown>,
    notFoundValue?: T,
  ): Promise<AdminRead<T>> => {
    const result = await client.rpc(name, args);
    if (!result.error) return { status: 'ok', value: result.data as T };
    const denial = denialOf(result.error);
    if (denial) return { status: 'denied', reason: denial };
    if (result.error.code === '22P02' && notFoundValue !== undefined)
      return { status: 'ok', value: notFoundValue };
    throw result.error;
  };

  const act = async (name: string, args: Record<string, unknown>): Promise<AdminActionResult> => {
    const { error } = await client.rpc(name, args);
    return error ? actionResult(error) : { status: 'done' };
  };

  return {
    getAccess: async () => {
      const { data, error } = await client.auth.getSession();
      if (error) throw error;
      const userId = data.session?.user.id;
      if (!userId) return 'forbidden';
      const user = await client
        .from('users')
        .select('role, status')
        .eq('id', userId)
        .maybeSingle<{ role: string; status: string }>();
      if (user.error) throw user.error;
      if (user.data?.role !== 'admin' || user.data.status !== 'active') return 'forbidden';
      const aal = await client.auth.mfa.getAuthenticatorAssuranceLevel();
      if (aal.error) throw aal.error;
      return aal.data.currentLevel === 'aal2' ? 'granted' : 'mfaRequired';
    },

    listReports: async (status) => {
      const reports: AdminReportSummary[] = [];
      let openCount: number;
      // 50件ずつ、すべてを読む
      for (;;) {
        const result = await read<{ open_count: number; reports: SummaryJson[] }>(
          'admin_list_reports',
          {
            p_status: status === 'all' ? null : DB_STATUSES[status],
            p_limit: PAGE,
            p_offset: reports.length,
          },
        );
        if (result.status === 'denied') return result;
        openCount = result.value.open_count;
        reports.push(...result.value.reports.map(toSummary));
        if (result.value.reports.length < PAGE) break;
      }
      // 対応を待っている通報は古い順（ダミーと同じ）。DB は新しい順で返す
      if (status === 'open' || status === 'inProgress') reports.reverse();
      return { status: 'ok', value: { openCount, reports } };
    },

    getReport: async (reportId) => {
      const result = await read<ReportJson | null>(
        'admin_get_report',
        { p_report_id: reportId },
        null,
      );
      if (result.status === 'denied') return result;
      return { status: 'ok', value: result.value && toDetail(result.value) };
    },

    updateReportStatus: (reportId, { status, note }) =>
      act('admin_update_report_status', {
        p_report_id: reportId,
        p_status: DB_STATUSES[status],
        p_note: note,
      }),

    hideReportedEvent: (reportId, { reasonCode, reasonNote }) =>
      act('admin_hide_event', {
        p_report_id: reportId,
        p_reason_code: DB_REASONS[reasonCode],
        p_reason_note: reasonNote,
      }),

    searchUsers: async (nickname) => {
      // 空の指定は DB が invalid_argument で断るため、呼ばずに空を返す（ダミーと同じ）
      if (nickname.trim() === '') return { status: 'ok', value: [] };
      const result = await client.rpc('admin_search_users', { p_nickname: nickname });
      if (result.error) {
        const denial = denialOf(result.error);
        if (denial) return { status: 'denied', reason: denial };
        // 見える文字がない指定も、空の指定と同じ
        if (result.error.code === 'P0001' && result.error.message === 'invalid_argument')
          return { status: 'ok', value: [] };
        throw result.error;
      }
      const rows = (result.data ?? []) as {
        user_id: string;
        nickname: string;
        status: 'active' | 'suspended';
      }[];
      return {
        status: 'ok',
        value: rows.map((row) => ({
          userId: row.user_id,
          nickname: row.nickname,
          status: row.status,
        })),
      };
    },

    getUser: async (userId) => {
      const result = await read<UserJson | null>('admin_get_user', { p_user_id: userId }, null);
      if (result.status === 'denied') return result;
      const row = result.value;
      if (!row) return { status: 'ok', value: null };
      return {
        status: 'ok',
        value: {
          userId: row.user_id,
          nickname: row.nickname,
          status: row.status,
          actions: row.actions.map((action) => ({
            id: String(action.id),
            action: ACTIONS[action.action] ?? 'suspend',
            reasonCode: action.reason_code === null ? null : (REASONS[action.reason_code] ?? null),
            reasonNote: action.reason_note,
            createdAt: action.created_at,
            eventTitle: action.event_title,
          })),
          suspensionImpact: row.suspension_impact && toImpact(row.suspension_impact),
        },
      };
    },

    suspendUser: async (userId, { reasonCode, reasonNote, reportId }) => {
      const result = await client.rpc('admin_suspend_user', {
        p_user_id: userId,
        p_reason_code: DB_REASONS[reasonCode],
        p_reason_note: reasonNote,
        p_report_id: reportId,
      });
      if (result.error) return actionResult(result.error);
      return { status: 'done', impact: toImpact(result.data as ImpactJson) };
    },

    unsuspendUser: (userId, { reasonNote }) =>
      act('admin_unsuspend_user', { p_user_id: userId, p_reason_note: reasonNote }),
  };
}
