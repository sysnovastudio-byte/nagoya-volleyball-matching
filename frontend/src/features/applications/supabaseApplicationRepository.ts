import type { SupabaseClient } from '@supabase/supabase-js';
import type { EventState } from '../events/types';
import { toPublicProfile, type ProfileRow } from '../profiles/supabaseProfileRepository';
import type {
  Applicant,
  ApplicationRepository,
  ApplicationStatus,
  ApplyRejection,
  DecisionRejection,
  MyParticipation,
  OwnActionRejection,
  RevokeRejection,
} from './types';

/** list_event_applicants の1行（supabase/schemas/30_applications.sql）。 */
interface ApplicantRow extends ProfileRow {
  participant_id: string;
  status: ApplicationStatus;
  applied_at: string;
}

/** get_my_participations の1行。 */
interface ParticipationRow {
  participant_id: string;
  event_id: string;
  status: ApplicationStatus;
  is_hidden: boolean;
  title: string | null;
  starts_at: string;
  ends_at: string;
  state: EventState | null;
}

/** get_event のうち、応募者一覧の見出しに使う列（supabase/schemas/20_events.sql）。 */
interface EventHeadRow {
  id: string;
  title: string | null;
  starts_at: string;
  ends_at: string;
  state: EventState | 'hidden';
  is_hidden: boolean;
  is_host: boolean;
  capacity: number | null;
  /** 主催者にだけ返る */
  approved_count: number | null;
}

/** 1回に取る件数の上限（各関数の p_limit の上限） */
const APPLICANTS_PAGE = 100;
const PARTICIPATIONS_PAGE = 50;

// DB の失敗のコード（P0001 の message）を、画面の断る理由に変える（docs/13 の4-1）。
// ここにないコードは、通信などの失敗と同じく例外にする

/** ログインし直せば直る（未ログイン・停止中・同意が古い）もの。 */
const SESSION_CODES = ['auth_required', 'not_allowed', 'agreement_required'];

const APPLY_REJECTIONS: Record<string, ApplyRejection> = {
  ...Object.fromEntries(SESSION_CODES.map((code) => [code, 'notLoggedIn' as const])),
  profile_required: 'profileRequired',
  own_event: 'ownEvent',
  already_applied: 'alreadyApplied',
  reapply_not_allowed: 'notReapplicable',
  application_limit: 'attemptLimit',
  event_closed: 'notAccepting',
  rate_limited: 'rateLimited',
  // ブロックを推測させないよう、理由を言わない（docs/11 の3-1）
  counterpart_unavailable: 'notAllowed',
  event_not_found: 'notFound',
};

const DECISION_REJECTIONS: Record<string, DecisionRejection> = {
  application_not_found: 'notFound',
  // 応募した人が停止・退会した
  counterpart_unavailable: 'notFound',
  invalid_status: 'notPending',
  capacity_full: 'full',
  capacity_max: 'capacityLimit',
  event_closed: 'notAccepting',
};

const REVOKE_REJECTIONS: Record<string, RevokeRejection> = {
  application_not_found: 'notFound',
  invalid_status: 'notApproved',
  invalid_reason: 'reasonRequired',
  event_closed: 'notAccepting',
};

const OWN_ACTION_REJECTIONS: Record<string, OwnActionRejection> = {
  application_not_found: 'notFound',
  invalid_status: 'invalidState',
  event_closed: 'notAccepting',
};

/** 関数の失敗（P0001）の message。ID の形でない値（22P02）は、ないものと同じにする。 */
function codeOf(error: { code?: string; message: string }) {
  if (error.code === '22P02') return 'application_not_found';
  return error.code === 'P0001' ? error.message : null;
}

export function createSupabaseApplicationRepository(client: SupabaseClient): ApplicationRepository {
  const rpc = async <T>(name: string, args?: Record<string, unknown>) => {
    const result = await client.rpc(name, args);
    if (result.error) throw result.error;
    return result.data as T;
  };

  /** 結果のない関数を呼び、断られたら対応表の理由を返す。表にない失敗は例外。 */
  const act = async <R extends string>(
    name: string,
    args: Record<string, unknown>,
    rejections: Record<string, R>,
  ): Promise<{ status: 'done' } | { status: 'rejected'; reason: R }> => {
    const { error } = await client.rpc(name, args);
    if (!error) return { status: 'done' };
    const reason = rejections[codeOf(error) ?? ''];
    if (reason) return { status: 'rejected', reason };
    throw error;
  };

  /** 上限ずつ全部を取る。 */
  const all = async <T>(name: string, args: Record<string, unknown>, size: number) => {
    const rows: T[] = [];
    for (;;) {
      const page = await rpc<T[]>(name, { ...args, p_limit: size, p_offset: rows.length });
      rows.push(...page);
      if (page.length < size) return rows;
    }
  };

  return {
    applyToEvent: async (eventId) => {
      const result = await act('apply_to_event', { p_event_id: eventId }, APPLY_REJECTIONS);
      return result.status === 'done' ? { status: 'applied' } : result;
    },

    approveApplication: async (id, options) => {
      const result = await client.rpc('approve_application', {
        p_participant_id: id,
        p_new_capacity: options?.expandCapacityTo ?? null,
      });
      if (result.error) {
        const reason = DECISION_REJECTIONS[codeOf(result.error) ?? ''];
        if (reason) return { status: 'rejected', reason };
        throw result.error;
      }
      const row = (result.data as { capacity_increased: boolean; capacity: number }[] | null)?.[0];
      if (!row) throw new Error('承認の結果がありません。');
      return { status: 'done', capacityIncreased: row.capacity_increased, capacity: row.capacity };
    },

    rejectApplication: (id) =>
      act('reject_application', { p_participant_id: id }, DECISION_REJECTIONS),

    revokeApproval: (id, reason) =>
      act('revoke_approval', { p_participant_id: id, p_reason: reason }, REVOKE_REJECTIONS),

    cancelParticipation: (id) =>
      act('cancel_participation', { p_participant_id: id }, OWN_ACTION_REJECTIONS),

    retractApplication: (id) =>
      act('retract_application', { p_participant_id: id }, OWN_ACTION_REJECTIONS),

    hideParticipation: (id) =>
      act(
        'hide_my_participation',
        { p_participant_id: id },
        { application_not_found: 'notFound', not_hideable: 'notHideable' },
      ),

    listApplicants: async (eventId) => {
      // 見出し（題名・日時・状態）は get_event から。主催者か・非表示かもここで分ける
      let head: EventHeadRow | undefined;
      try {
        head = (await rpc<EventHeadRow[]>('get_event', { p_event_id: eventId }))[0];
      } catch (error) {
        if (error instanceof Object && 'code' in error && error.code === '22P02')
          return { status: 'notFound' };
        throw error;
      }
      if (!head) return { status: 'notFound' };
      if (!head.is_host) return { status: 'forbidden', reason: 'notHost' };
      if (head.is_hidden || head.state === 'hidden' || head.title === null)
        return { status: 'forbidden', reason: 'hidden' };
      const { title, state } = head;

      let rows: ApplicantRow[];
      try {
        rows = await all<ApplicantRow>(
          'list_event_applicants',
          { p_event_id: eventId },
          APPLICANTS_PAGE,
        );
      } catch (error) {
        // 見出しを取った後に非表示になった場合など
        if (error instanceof Object && 'message' in error && error.message === 'event_not_found')
          return { status: 'forbidden', reason: 'hidden' };
        throw error;
      }
      const applicants = rows.map((row): Applicant => ({
        applicationId: row.participant_id,
        status: row.status,
        appliedAt: row.applied_at,
        // プロフィールがない人（ふつうはいない）は、退会した人と同じに示す
        profile: toPublicProfile(row) ?? { userId: row.user_id, isWithdrawn: true },
      }));
      return {
        status: 'ready',
        list: {
          event: {
            id: head.id,
            title,
            startsAt: head.starts_at,
            endsAt: head.ends_at,
            state,
            capacity: head.capacity ?? 0,
            approvedCount: Number(head.approved_count ?? 0),
            // 開催開始前で、中止でない（list_event_applicants の判定と同じ）
            canDecide: state === 'open' || state === 'full',
          },
          applicants,
        },
      };
    },

    getMyParticipations: async () => {
      const { data, error } = await client.auth.getSession();
      if (error) throw error;
      if (!data.session) return [];
      const rows = await all<ParticipationRow>('get_my_participations', {}, PARTICIPATIONS_PAGE);
      return rows.map((row): MyParticipation => ({
        applicationId: row.participant_id,
        status: row.status,
        // 非表示の募集は開催日時だけ（docs/11 の4-4）
        event:
          row.is_hidden || row.title === null || row.state === null
            ? { hidden: true, startsAt: row.starts_at, endsAt: row.ends_at }
            : {
                hidden: false,
                id: row.event_id,
                title: row.title,
                startsAt: row.starts_at,
                endsAt: row.ends_at,
                state: row.state,
              },
      }));
    },
  };
}
