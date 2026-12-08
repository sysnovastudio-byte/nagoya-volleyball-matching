-- =====================================================================
-- 手で試すための2人目の利用者（ログインできる）を作る（開発用プロジェクト volleiko-dev だけ。本番では使わない）
--
-- - 応募・承認などを、自分のアカウントと2人で試すため。内容はすべて架空
-- - メールアドレス：seed-member@example.com（メールは届かない。認証済みとして作るため、届かなくてよい）
-- - パスワード：下の「ここにパスワード」を、実行する前に SQL Editor の中だけで書き換える。
--   **書き換えた SQL を保存・コミットしない**（Public リポジトリ）。パスワードはパスワード管理ツールに置く
-- - プロフィール（試験用の参加者）も作るため、ログインした直後から応募・募集の作成ができる
-- - 何度実行しても同じ（作成済みなら何もしない）。消すときは test_member_delete.sql
-- - supabase/seed/*.sql ではないため、db reset・supabase start では流れない
-- =====================================================================

do $$
declare
  -- ↓ 実行する前に書き換える（8文字以上）
  v_password text := 'ここにパスワード';
  v_id uuid := '5eed0000-0000-4000-8000-000000000002';
begin
  if v_password = 'ここにパスワード' or char_length(v_password) < 8 then
    raise exception 'パスワードを8文字以上に書き換えてから実行してください';
  end if;
  if exists (select 1 from auth.users where id = v_id) then
    raise notice '試験用の参加者は作成済みです（何もしません）';
    return;
  end if;

  -- 登録のトリガー（private.handle_new_user）が、生年月日と同意の版から users などを作る
  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change, email_change_token_new,
    email_change_token_current, phone_change, phone_change_token, reauthentication_token
  )
  values (
    '00000000-0000-0000-0000-000000000000',
    v_id,
    'authenticated',
    'authenticated',
    'seed-member@example.com',
    extensions.crypt(v_password, extensions.gen_salt('bf')),
    now(),
    '{"provider": "email", "providers": ["email"]}',
    jsonb_build_object(
      'birthdate', '1995-07-15',
      'agreements', (select jsonb_object_agg(c.document, c.version) from private.current_document_versions() as c)
    ),
    now(),
    now(),
    '', '', '', '', '', '', '', ''
  );

  -- メールアドレスとパスワードでログインするための記録
  insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (
    v_id::text,
    v_id,
    jsonb_build_object('sub', v_id::text, 'email', 'seed-member@example.com', 'email_verified', true),
    'email',
    now(),
    now(),
    now()
  );

  insert into public.profiles (user_id, nickname, experience_level, bio)
  values (v_id, '試験用の参加者', 'beginner', '開発用の試験で応募するための、架空の参加者です。');
end;
$$;

-- 作られたか（1 のはず）
select count(*) as test_member from public.profiles where user_id = '5eed0000-0000-4000-8000-000000000002';
