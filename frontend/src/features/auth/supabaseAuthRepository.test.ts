import { AuthApiError, type SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseProfileRepository } from '../profiles/supabaseProfileRepository';
import { createSupabaseAuthRepository } from './supabaseAuthRepository';
import { BotCheckFailedError } from './types';

const session = { data: { session: { user: { id: 'u1', email: 'a@example.com' } } }, error: null };

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(overrides: {
  auth?: Record<string, unknown>;
  rows?: Record<string, unknown>;
  rpc?: (name: string, args: unknown) => unknown;
}) {
  const from = (table: string) => {
    const query = {
      select: () => query,
      eq: () => query,
      maybeSingle: () => Promise.resolve({ data: overrides.rows?.[table] ?? null, error: null }),
    };
    return query;
  };
  return {
    auth: { getSession: () => Promise.resolve(session), ...overrides.auth },
    from,
    rpc: (name: string, args: unknown) => Promise.resolve(overrides.rpc?.(name, args)),
  } as unknown as SupabaseClient;
}

const signUpInput = {
  email: 'a@example.com',
  password: 'password-123',
  birthdate: '1990-01-01',
  agreements: [
    { document: 'terms' as const, version: '2026-12-01' },
    { document: 'privacy' as const, version: '2026-12-01' },
    { document: 'message_review' as const, version: '2026-12-01' },
  ],
};

describe('createSupabaseAuthRepository', () => {
  it('登録で、生年月日と同意の版を登録のトリガーが読む形で送る', async () => {
    const signUp = vi.fn().mockResolvedValue({ data: {}, error: null });
    const repository = createSupabaseAuthRepository(fakeClient({ auth: { signUp } }));

    await expect(repository.signUp(signUpInput)).resolves.toEqual({ status: 'confirmationSent' });
    expect(signUp).toHaveBeenCalledWith({
      email: 'a@example.com',
      password: 'password-123',
      options: {
        emailRedirectTo: `${window.location.origin}/auth/confirm`,
        data: {
          birthdate: '1990-01-01',
          agreements: { terms: '2026-12-01', privacy: '2026-12-01', message_review: '2026-12-01' },
        },
      },
    });
  });

  it.each([
    ['signup_agreement_outdated', 500, undefined, 'outdatedAgreement'],
    ['signup_underage', 500, undefined, 'invalid'],
    ['signup_birthdate_invalid', 500, undefined, 'invalid'],
    ['Password is too weak', 422, 'weak_password', 'invalid'],
  ])(
    '登録のトリガー・認証の失敗 %s を、画面の理由に変える',
    async (message, status, code, reason) => {
      const signUp = vi
        .fn()
        .mockResolvedValue({ data: {}, error: new AuthApiError(message, status, code) });
      const repository = createSupabaseAuthRepository(fakeClient({ auth: { signUp } }));

      await expect(repository.signUp(signUpInput)).resolves.toEqual({ status: 'rejected', reason });
    },
  );

  it('登録で、知らない失敗は通信の失敗として例外にする', async () => {
    const error = new AuthApiError(
      'Email address not authorized',
      400,
      'email_address_not_authorized',
    );
    const signUp = vi.fn().mockResolvedValue({ data: {}, error });
    const repository = createSupabaseAuthRepository(fakeClient({ auth: { signUp } }));

    await expect(repository.signUp(signUpInput)).rejects.toBe(error);
  });

  it('ログインで、未認証とパスワードの誤りを同じ理由にする', async () => {
    for (const code of ['invalid_credentials', 'email_not_confirmed']) {
      const signInWithPassword = vi
        .fn()
        .mockResolvedValue({ data: {}, error: new AuthApiError('x', 400, code) });
      const repository = createSupabaseAuthRepository(fakeClient({ auth: { signInWithPassword } }));
      await expect(repository.signIn({ email: 'a@example.com', password: 'x' })).resolves.toEqual({
        status: 'rejected',
        reason: 'invalidCredentials',
      });
    }
  });

  it('Bot対策のトークンを Supabase Auth に渡し、確認の失敗は BotCheckFailedError にする', async () => {
    const failed = { data: {}, error: new AuthApiError('x', 400, 'captcha_failed') };
    const signInWithPassword = vi.fn().mockResolvedValue(failed);
    const resetPasswordForEmail = vi.fn().mockResolvedValue({ data: {}, error: null });
    const repository = createSupabaseAuthRepository(
      fakeClient({ auth: { signInWithPassword, resetPasswordForEmail } }),
    );

    await expect(
      repository.signIn({ email: 'a@example.com', password: 'x', captchaToken: 't1' }),
    ).rejects.toBeInstanceOf(BotCheckFailedError);
    expect(signInWithPassword).toHaveBeenCalledWith({
      email: 'a@example.com',
      password: 'x',
      options: { captchaToken: 't1' },
    });
    // ログイン中のパスワードの変更も、CAPTCHA 保護がトークンを求める
    await repository.requestPasswordChange({ captchaToken: 't2' });
    expect(resetPasswordForEmail).toHaveBeenCalledWith(
      'a@example.com',
      expect.objectContaining({ captchaToken: 't2' }),
    );
  });

  it('メールの送信の回数の制限は、受け付けた扱いにする', async () => {
    const resend = vi.fn().mockResolvedValue({
      data: {},
      error: new AuthApiError('x', 429, 'over_email_send_rate_limit'),
    });
    const repository = createSupabaseAuthRepository(fakeClient({ auth: { resend } }));

    await expect(repository.resendVerification({ email: 'a@example.com' })).resolves.toEqual({
      status: 'sent',
    });
  });

  it('期限切れのリンクを、再送を案内する理由に変える', async () => {
    const exchangeCodeForSession = vi
      .fn()
      .mockResolvedValue({ data: {}, error: new AuthApiError('x', 403, 'otp_expired') });
    const repository = createSupabaseAuthRepository(
      fakeClient({ auth: { exchangeCodeForSession } }),
    );

    await expect(repository.verifyEmail('code')).resolves.toEqual({
      status: 'rejected',
      reason: 'expired',
    });
  });

  it('再設定のリンクを確かめる前は、新しいパスワードを設定できない', async () => {
    const updateUser = vi.fn().mockResolvedValue({ data: {}, error: null });
    const signOut = vi.fn().mockResolvedValue({ error: null });
    const exchangeCodeForSession = vi.fn().mockResolvedValue({ data: {}, error: null });
    const repository = createSupabaseAuthRepository(
      fakeClient({ auth: { updateUser, signOut, exchangeCodeForSession } }),
    );

    await expect(repository.updatePassword({ password: 'new-password-1' })).resolves.toEqual({
      status: 'rejected',
      reason: 'expired',
    });
    expect(updateUser).not.toHaveBeenCalled();

    await repository.verifyPasswordReset('code');
    await expect(repository.updatePassword({ password: 'new-password-1' })).resolves.toEqual({
      status: 'updated',
    });
    expect(signOut).toHaveBeenCalledWith({ scope: 'others' });
  });

  it('ログイン状態は DB の自分の行から作り、退会の処理中はログインしていない扱いにする', async () => {
    const active = createSupabaseAuthRepository(
      fakeClient({
        rows: { users: { role: 'user', status: 'active' }, profiles: { nickname: 'たろう' } },
      }),
    );
    await expect(active.getViewer()).resolves.toEqual({
      role: 'user',
      status: 'active',
      profile: { nickname: 'たろう' },
    });

    const withdrawing = createSupabaseAuthRepository(
      fakeClient({ rows: { users: { role: 'user', status: 'withdrawing' } } }),
    );
    await expect(withdrawing.getViewer()).resolves.toBeNull();
  });
});

describe('createSupabaseProfileRepository', () => {
  const row = {
    user_id: 'u2',
    nickname: 'はなこ',
    experience_level: 'beginner',
    bio: null,
    gender: 'no_answer',
    age_group: '60s_plus',
    is_withdrawn: false,
  };

  it('DB の値の名前を、画面の値の名前に変える。未登録の人は含めない', async () => {
    const unregistered = { ...row, user_id: 'u3', nickname: null, experience_level: null };
    const withdrawn = { ...row, user_id: 'u4', is_withdrawn: true };
    const repository = createSupabaseProfileRepository(
      fakeClient({ rpc: () => ({ data: [row, unregistered, withdrawn], error: null }) }),
    );

    await expect(repository.getProfiles(['u2', 'u3', 'u4'])).resolves.toEqual([
      {
        userId: 'u2',
        isWithdrawn: false,
        nickname: 'はなこ',
        experienceLevel: 'beginner',
        bio: null,
        ageGroup: 'sixtiesPlus',
        gender: 'noAnswer',
      },
      { userId: 'u4', isWithdrawn: true },
    ]);
  });

  it('保存で、画面の値を DB の値に変え、紛らわしい名前を入力の誤りにする', async () => {
    const rpc = vi.fn().mockReturnValue({ error: { message: 'confusing_nickname' } });
    const repository = createSupabaseProfileRepository(fakeClient({ rpc }));

    await expect(
      repository.saveProfile({
        nickname: '運営',
        experienceLevel: 'beginner',
        bio: null,
        gender: 'noAnswer',
      }),
    ).resolves.toEqual({ status: 'rejected', reason: 'invalid' });
    expect(rpc).toHaveBeenCalledWith('save_profile', {
      p_nickname: '運営',
      p_experience_level: 'beginner',
      p_bio: null,
      p_gender: 'no_answer',
    });
  });
});
