import type { SupabaseClient } from '@supabase/supabase-js';
import type { ProfileRow } from '../profiles/supabaseProfileRepository';
import type {
  ReportReason,
  ReportRepository,
  ReportTargetResult,
  SubmitReportResult,
} from './types';

// 理由の値の名前の違い（docs/12 の3章。DB は supabase/schemas/70_reports_admin.sql の is_report_reason）
export const DB_REASONS: Record<ReportReason, string> = {
  harassment: 'harassment',
  solicitation: 'solicitation',
  falseInformation: 'false_information',
  dating: 'dating',
  dangerousOrIllegal: 'dangerous_or_illegal',
  personalInformation: 'personal_information',
  other: 'other',
};

type SubmitRejection = Extract<SubmitReportResult, { status: 'rejected' }>['reason'];

// submit_report の失敗のコード（P0001 の message）を、画面の断る理由に変える（docs/13 の4-1）。表にないコードは例外
const SUBMIT_REJECTIONS: Record<string, SubmitRejection> = {
  // ログインし直せば直る（未ログイン・停止中・退会中）
  auth_required: 'notLoggedIn',
  not_allowed: 'notLoggedIn',
  invalid_argument: 'invalid',
  rate_limited: 'rateLimited',
  already_reported: 'duplicate',
  // 見られない・ない・退会した人・自分のものは、どれも同じ（ほかの人のものがあるかを知らせない）
  report_target_not_found: 'notFound',
  // ID の形でない値は、ない対象と同じにする
  '22P02': 'notFound',
};

function codeOf(error: { code?: string; message: string }) {
  if (error.code === '22P02') return '22P02';
  return error.code === 'P0001' ? error.message : '';
}

const isInvalidId = (error: unknown) =>
  error instanceof Object && 'code' in error && error.code === '22P02';

/** messages の行（RLS で、当事者の会話のものだけが読める）。 */
interface MessageRow {
  id: string;
  conversation_id: string;
  sender_id: string;
  body: string;
  created_at: string;
}

/** get_event の行のうち、使う列。 */
interface EventRow {
  title: string | null;
  is_hidden: boolean;
  is_host: boolean;
}

const NOT_FOUND: ReportTargetResult = { status: 'rejected', reason: 'notFound' };

/**
 * 通報の窓口の Supabase の実装（送る側だけ。管理者の画面は接続の PR 7）。
 * 通報の画面に示す対象は、専用の関数がないため、プロフィール（get_profiles）・募集（get_event）・
 * メッセージ（messages の RLS）から読む。送れるかの最後の判定は submit_report が行う。
 */
export function createSupabaseReportRepository(client: SupabaseClient): ReportRepository {
  const myUserId = async () => {
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    return data.session?.user.id ?? null;
  };

  const getProfile = async (userId: string) => {
    const result = await client.rpc('get_profiles', { p_user_ids: [userId] });
    if (result.error) throw result.error;
    return ((result.data ?? []) as ProfileRow[])[0];
  };

  const findTarget = async (
    me: string,
    kind: 'user' | 'event' | 'message',
    targetId: string,
  ): Promise<ReportTargetResult> => {
    if (kind === 'user') {
      if (targetId === me) return NOT_FOUND;
      const row = await getProfile(targetId);
      // 退会した人（DB-30）・プロフィールのない人は通報できない
      if (!row || row.is_withdrawn || row.nickname === null) return NOT_FOUND;
      return { status: 'ok', target: { kind, id: targetId, nickname: row.nickname } };
    }
    if (kind === 'event') {
      const result = await client.rpc('get_event', { p_event_id: targetId });
      if (result.error) throw result.error;
      const row = ((result.data ?? []) as EventRow[])[0];
      // 非表示・自分の募集は通報できない
      if (!row || row.is_hidden || row.is_host || row.title === null) return NOT_FOUND;
      return { status: 'ok', target: { kind, id: targetId, title: row.title } };
    }
    const { data: message, error } = await client
      .from('messages')
      .select('id, conversation_id, sender_id, body, created_at')
      .eq('id', targetId)
      .maybeSingle<MessageRow>();
    if (error) throw error;
    if (!message || message.sender_id === me) return NOT_FOUND;
    // 退会した人のメッセージも通報できる（DB-30）。名前は null（「退会したユーザー」）
    const sender = await getProfile(message.sender_id);
    return {
      status: 'ok',
      target: {
        kind,
        id: message.id,
        senderNickname: sender && !sender.is_withdrawn ? sender.nickname : null,
        body: message.body,
        createdAt: message.created_at,
        conversationId: message.conversation_id,
      },
    };
  };

  return {
    getReportTarget: async (kind, targetId) => {
      const me = await myUserId();
      if (me === null) return { status: 'rejected', reason: 'notLoggedIn' };
      try {
        return await findTarget(me, kind, targetId);
      } catch (error) {
        if (isInvalidId(error)) return NOT_FOUND;
        // 停止中・退会中など、読める状態でない
        if (
          SUBMIT_REJECTIONS[codeOf(error as { code?: string; message: string })] === 'notLoggedIn'
        )
          return { status: 'rejected', reason: 'notLoggedIn' };
        throw error;
      }
    },

    submitReport: async ({ kind, targetId, reason, detail }) => {
      const { error } = await client.rpc('submit_report', {
        p_kind: kind,
        p_target_id: targetId,
        p_reason: DB_REASONS[reason],
        p_detail: detail,
      });
      if (!error) return { status: 'done' };
      const rejection = SUBMIT_REJECTIONS[codeOf(error)];
      if (rejection) return { status: 'rejected', reason: rejection };
      throw error;
    },
  };
}
