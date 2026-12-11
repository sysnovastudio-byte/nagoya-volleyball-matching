import type { AuthError, SupabaseClient } from '@supabase/supabase-js';
import {
  BotCheckFailedError,
  type AgreementDocument,
  type AuthRepository,
  type EmailLinkResult,
  type Viewer,
} from './types';

/** 画面のメールのリンクの行き先。Supabase の「Redirect URLs」に、この形を許可しておく。 */
export const EMAIL_CONFIRM_PATH = '/auth/confirm';
export const PASSWORD_RESET_CONFIRM_PATH = '/password-reset/confirm';

/** 入力の誤りとして扱う Supabase Auth のエラーのコード（それ以外は通信の失敗として例外にする）。 */
const INVALID_INPUT_CODES = new Set([
  'validation_failed',
  'email_address_invalid',
  'weak_password',
  'same_password',
]);

/** メールの送信の回数の制限。登録の有無を見分けられないよう、受け付けた扱いにする（types.ts の EmailRequestResult）。 */
const RATE_LIMIT_CODES = new Set(['over_email_send_rate_limit', 'over_request_rate_limit']);

/** Bot対策の確認の失敗（CAPTCHA 保護）は、画面が確認をやり直せるよう別の例外にする。 */
function rethrow(error: AuthError): never {
  if (error.code === 'captcha_failed') throw new BotCheckFailedError();
  throw error;
}

function isInvalidInput(error: AuthError) {
  return error.code !== undefined && INVALID_INPUT_CODES.has(error.code);
}

/** リンクの確かめの失敗。期限切れは再送を案内する。それ以外（別のブラウザで開いた・使用済み）は不正なリンク。 */
function linkRejection(error: AuthError): EmailLinkResult {
  return {
    status: 'rejected',
    reason:
      error.code === 'otp_expired' || error.code === 'flow_state_expired' ? 'expired' : 'invalid',
  };
}

/**
 * 登録のトリガー（supabase/schemas/10_auth.sql の handle_new_user）が返すコードで、断る理由を分ける。
 * トリガーの例外は HTTP 500 で、本文の message にコードだけが入る（docs/06 の12-1 の #2）。
 */
function signUpRejection(error: AuthError) {
  if (error.message === 'signup_agreement_outdated') return 'outdatedAgreement' as const;
  if (error.message.startsWith('signup_') || isInvalidInput(error)) return 'invalid' as const;
  return null;
}

const viewerListeners = new Set<() => void>();

/** プロフィールの保存など、Supabase Auth の外でログイン状態の表示が変わったときに呼ぶ。 */
export function notifyViewerChange() {
  for (const listener of viewerListeners) listener();
}

/**
 * Supabase Auth の窓口。role・status は JWT ではなく、毎回 DB（users・profiles の自分の行）から読む（docs/06 の6-3）。
 * ここでの判定は表示のためだけのもの。権限は DB が判定する。
 */
export function createSupabaseAuthRepository(client: SupabaseClient): AuthRepository {
  // 再設定のリンクを確かめた後だけ、新しいパスワードを設定できる（開いたタブの中だけ覚える）
  let recovering = false;
  const redirect = (path: string) => `${window.location.origin}${path}`;

  return {
    getViewer: async () => {
      const { data, error } = await client.auth.getSession();
      if (error) throw error;
      const userId = data.session?.user.id;
      if (!userId) return null;
      const [user, profile] = await Promise.all([
        client
          .from('users')
          .select('role, status')
          .eq('id', userId)
          .maybeSingle<{ role: Viewer['role']; status: string }>(),
        client
          .from('profiles')
          .select('nickname')
          .eq('user_id', userId)
          .maybeSingle<{ nickname: string }>(),
      ]);
      if (user.error) throw user.error;
      if (profile.error) throw profile.error;
      const row = user.data;
      // 退会の処理中・退会済みは、ログインしていないものとして扱う
      if (!row || (row.status !== 'active' && row.status !== 'suspended')) return null;
      const nickname = profile.data?.nickname;
      return {
        role: row.role,
        status: row.status,
        profile: nickname === undefined ? null : { nickname },
      };
    },

    onViewerChange: (listener) => {
      viewerListeners.add(listener);
      // コールバックの中で Supabase の関数を待つと止まるため、次の機会に呼ぶ（supabase-js の注意）
      const { data } = client.auth.onAuthStateChange(() => {
        setTimeout(listener, 0);
      });
      return () => {
        viewerListeners.delete(listener);
        data.subscription.unsubscribe();
      };
    },

    signIn: async ({ email, password, captchaToken }) => {
      const { error } = await client.auth.signInWithPassword({
        email,
        password,
        options: { captchaToken },
      });
      if (!error) return { status: 'signedIn' };
      // 未認証も同じ理由にまとめる（docs/07 の3章）
      if (
        error.code === 'invalid_credentials' ||
        error.code === 'email_not_confirmed' ||
        isInvalidInput(error)
      ) {
        return { status: 'rejected', reason: 'invalidCredentials' };
      }
      return rethrow(error);
    },

    signUp: async ({ email, password, birthdate, agreements, captchaToken }) => {
      const versions: Partial<Record<AgreementDocument, string>> = {};
      for (const { document, version } of agreements) versions[document] = version;
      const { error } = await client.auth.signUp({
        email,
        password,
        options: {
          emailRedirectTo: redirect(EMAIL_CONFIRM_PATH),
          captchaToken,
          // 登録のトリガーが1度だけ読む（handle_new_user）
          data: { birthdate, agreements: versions },
        },
      });
      if (!error) return { status: 'confirmationSent' };
      const reason = signUpRejection(error);
      if (reason) return { status: 'rejected', reason };
      return rethrow(error);
    },

    verifyEmail: async (code) => {
      const { error } = await client.auth.exchangeCodeForSession(code);
      return error ? linkRejection(error) : { status: 'verified' };
    },

    resendVerification: async ({ email, captchaToken }) => {
      const { error } = await client.auth.resend({
        type: 'signup',
        email,
        options: { emailRedirectTo: redirect(EMAIL_CONFIRM_PATH), captchaToken },
      });
      if (!error || (error.code && RATE_LIMIT_CODES.has(error.code))) return { status: 'sent' };
      if (isInvalidInput(error)) return { status: 'rejected', reason: 'invalid' };
      return rethrow(error);
    },

    requestPasswordReset: async ({ email, captchaToken }) => {
      const { error } = await client.auth.resetPasswordForEmail(email, {
        redirectTo: redirect(PASSWORD_RESET_CONFIRM_PATH),
        captchaToken,
      });
      if (!error || (error.code && RATE_LIMIT_CODES.has(error.code))) return { status: 'sent' };
      if (isInvalidInput(error)) return { status: 'rejected', reason: 'invalid' };
      return rethrow(error);
    },

    requestPasswordChange: async ({ captchaToken } = {}) => {
      const { data, error: sessionError } = await client.auth.getSession();
      if (sessionError) throw sessionError;
      // 宛先は、ログイン中の人の登録しているアドレス（画面から受け取らない）
      const email = data.session?.user.email;
      if (!email) return { status: 'rejected', reason: 'notLoggedIn' };
      // ログイン中でも、CAPTCHA 保護は再設定のメールの申し込みにトークンを求める
      const { error } = await client.auth.resetPasswordForEmail(email, {
        redirectTo: redirect(PASSWORD_RESET_CONFIRM_PATH),
        captchaToken,
      });
      if (!error || (error.code && RATE_LIMIT_CODES.has(error.code))) return { status: 'sent' };
      return rethrow(error);
    },

    verifyPasswordReset: async (code) => {
      const { error } = await client.auth.exchangeCodeForSession(code);
      if (error) return linkRejection(error);
      recovering = true;
      return { status: 'verified' };
    },

    updatePassword: async ({ password }) => {
      if (!recovering) return { status: 'rejected', reason: 'expired' };
      const { error } = await client.auth.updateUser({ password });
      if (error) {
        if (isInvalidInput(error)) return { status: 'rejected', reason: 'invalid' };
        if (error.code === 'session_not_found' || error.code === 'session_expired') {
          recovering = false;
          return { status: 'rejected', reason: 'expired' };
        }
        throw error;
      }
      recovering = false;
      // ほかの端末のログインを終わらせる（2026-11-27 の決定）
      const { error: signOutError } = await client.auth.signOut({ scope: 'others' });
      if (signOutError) throw signOutError;
      return { status: 'updated' };
    },

    signOut: async () => {
      recovering = false;
      // この端末だけログアウトする
      const { error } = await client.auth.signOut({ scope: 'local' });
      if (error) throw error;
    },

    getTotpFactorId: async () => {
      const { data, error } = await client.auth.mfa.listFactors();
      if (error) throw error;
      // totp は確認まで済んだものだけ
      return data.totp[0]?.id ?? null;
    },

    enrollTotp: async () => {
      const listed = await client.auth.mfa.listFactors();
      if (listed.error) throw listed.error;
      // 途中でやめた登録が残っていると、新しく作れないことがあるため消す
      for (const factor of listed.data.all) {
        if (factor.factor_type === 'totp' && factor.status === 'unverified') {
          const { error } = await client.auth.mfa.unenroll({ factorId: factor.id });
          if (error) throw error;
        }
      }
      const { data, error } = await client.auth.mfa.enroll({ factorType: 'totp' });
      if (error) throw error;
      return { factorId: data.id, qrCode: data.totp.qr_code, secret: data.totp.secret };
    },

    verifyTotp: async (factorId, code) => {
      const { error } = await client.auth.mfa.challengeAndVerify({ factorId, code });
      if (!error) return 'verified';
      // 数字の誤り・期限切れ（Supabase Auth のエラーコード）
      if (error.code === 'mfa_verification_failed' || error.code === 'mfa_challenge_expired')
        return 'invalidCode';
      throw error;
    },
  };
}
