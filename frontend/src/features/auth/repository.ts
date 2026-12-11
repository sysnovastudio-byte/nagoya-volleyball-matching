import { lazyDev } from '../../lib/lazyDev';
import { supabase } from '../../lib/supabase';
import { createSupabaseAuthRepository } from './supabaseAuthRepository';
import type { AuthRepository } from './types';

/** 認証の仕組みに接続していない。画面は、通信の失敗と分けて案内する。 */
export class AuthNotConnectedError extends Error {
  constructor() {
    super('認証の仕組みに接続していません。');
    this.name = 'AuthNotConnectedError';
  }
}

const notConnected = () => Promise.reject(new AuthNotConnectedError());

/**
 * Supabase の URL とキーがない場合の実装。
 * 誰もログインしていないものとして扱い、ログイン・登録・認証・再設定は「接続していません」の失敗にする。
 */
export const notConnectedAuthRepository: AuthRepository = {
  getViewer: () => Promise.resolve(null),
  onViewerChange: () => () => undefined,
  signIn: notConnected,
  signUp: notConnected,
  verifyEmail: notConnected,
  resendVerification: notConnected,
  requestPasswordReset: notConnected,
  requestPasswordChange: notConnected,
  verifyPasswordReset: notConnected,
  updatePassword: notConnected,
  signOut: notConnected,
  getTotpFactorId: notConnected,
  enrollTotp: notConnected,
  verifyTotp: notConnected,
};

/**
 * 開発時に VITE_USE_DEV_DATA=true のときだけ、開発用の帯で切り替えるログイン状態を読み込む。
 * それ以外は Supabase Auth（URL とキーがなければ「接続していない」実装）。
 */
function createRepository(): AuthRepository {
  // 本番用のビルドで読み込みごと消えるよう、条件はこの場に直接書く（別のファイルの定数にすると残る）
  if (import.meta.env.DEV && import.meta.env.VITE_USE_DEV_DATA === 'true') {
    const repository = lazyDev(
      async () => (await import('../../dev/devRepositories')).devAuthRepository,
    );
    return {
      getViewer: async () => (await repository()).getViewer(),
      onViewerChange: (listener) => {
        let unsubscribe: (() => void) | undefined;
        let active = true;
        void repository().then((loaded) => {
          if (active) unsubscribe = loaded.onViewerChange(listener);
        });
        return () => {
          active = false;
          unsubscribe?.();
        };
      },
      signIn: async (input) => (await repository()).signIn(input),
      signUp: async (input) => (await repository()).signUp(input),
      verifyEmail: async (token) => (await repository()).verifyEmail(token),
      resendVerification: async (input) => (await repository()).resendVerification(input),
      requestPasswordReset: async (input) => (await repository()).requestPasswordReset(input),
      requestPasswordChange: async (input) => (await repository()).requestPasswordChange(input),
      verifyPasswordReset: async (token) => (await repository()).verifyPasswordReset(token),
      updatePassword: async (input) => (await repository()).updatePassword(input),
      signOut: async () => (await repository()).signOut(),
      getTotpFactorId: async () => (await repository()).getTotpFactorId(),
      enrollTotp: async () => (await repository()).enrollTotp(),
      verifyTotp: async (factorId, code) => (await repository()).verifyTotp(factorId, code),
    };
  }
  return supabase ? createSupabaseAuthRepository(supabase) : notConnectedAuthRepository;
}

export const authRepository = createRepository();
