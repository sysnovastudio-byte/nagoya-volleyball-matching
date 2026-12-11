import { FunctionsHttpError, type SupabaseClient } from '@supabase/supabase-js';
import type { AccountRepository, WithdrawalCheck, WithdrawResult } from './types';

/** get_withdrawal_check の結果（supabase/schemas/80_withdrawal.sql）。 */
type CheckJson =
  | { status: 'available'; approved_participations: number; pending_applications: number }
  | {
      status: 'hosting_upcoming';
      events: { id: string; title: string; starts_at: string; ends_at: string }[];
    }
  | { status: 'unavailable'; reason: 'admin' | 'suspended' };

type WithdrawRejection = Extract<WithdrawResult, { status: 'rejected' }>['reason'];

// Edge Function withdraw-account が返す error を、画面の理由に変える（docs/13 の4-1）。表にないものは例外
const WITHDRAW_REJECTIONS: Record<string, WithdrawRejection> = {
  wrong_password: 'wrongPassword',
  hosting_upcoming_events: 'hostingUpcoming',
  not_allowed: 'notAllowed',
  auth_required: 'notAllowed',
};

function toCheck(row: CheckJson): WithdrawalCheck {
  if (row.status === 'available') {
    return {
      status: 'available',
      impact: {
        approvedParticipations: row.approved_participations,
        pendingApplications: row.pending_applications,
      },
    };
  }
  if (row.status === 'hosting_upcoming') {
    return {
      status: 'hostingUpcoming',
      events: row.events.map((event) => ({
        id: event.id,
        title: event.title,
        startsAt: event.starts_at,
        endsAt: event.ends_at,
      })),
    };
  }
  return { status: 'unavailable', reason: row.reason };
}

/**
 * 退会の窓口の Supabase の実装。事前確認は get_withdrawal_check、退会は Edge Function withdraw-account
 * （パスワードの再入力を確かめ、段階1〜5を行う。docs/06の5-8）。
 */
export function createSupabaseAccountRepository(client: SupabaseClient): AccountRepository {
  return {
    getWithdrawalCheck: async () => {
      const result = await client.rpc('get_withdrawal_check');
      const { error } = result;
      if (!error) return toCheck(result.data as CheckJson);
      // 未ログイン・退会の手続き中は、ログインしていないものとして扱う
      if (
        error.code === 'P0001' &&
        (error.message === 'auth_required' || error.message === 'not_allowed')
      )
        return { status: 'unavailable', reason: 'notLoggedIn' };
      throw error;
    },

    withdraw: async ({ password }) => {
      const result = await client.functions.invoke<unknown>('withdraw-account', {
        body: { password },
      });
      const error: unknown = result.error;
      if (error) {
        if (error instanceof FunctionsHttpError) {
          const body: unknown = await (error.context as Response).json().catch(() => null);
          const code = body instanceof Object && 'error' in body ? String(body.error) : '';
          const reason = WITHDRAW_REJECTIONS[code];
          if (reason) return { status: 'rejected', reason };
        }
        throw error instanceof Error ? error : new Error('退会できませんでした。');
      }
      // 退会した（途中で止まっても、段階1は終わり、ログインできない。運営者が続ける。DB-25）。
      // 認証アカウントは消えているため、この端末のログインの記録だけを消す。サーバーが断っても記録は消える
      await client.auth.signOut({ scope: 'local' }).catch(() => undefined);
      return { status: 'withdrawn' };
    },
  };
}
