-- =====================================================================
-- 手で試すための管理用のアカウント（ログインできる）を作る（開発用プロジェクト volleiko-dev だけ。本番では使わない）
--
-- - 管理の画面（docs/13 の4-1 の #7）を試すため。メールを使わずに作る（test_member_insert.sql と同じ形）
-- - メールアドレス：seed-admin@example.com（メールは届かない。認証済みとして作るため、届かなくてよい）
-- - パスワード：下の「ここにパスワード」を、実行する前に SQL Editor の中だけで書き換える。
--   **書き換えた SQL を保存・コミットしない**（Public リポジトリ）。パスワードはパスワード管理ツールに置く
-- - 一般の利用者（role = user）として作る。**プロフィールは作らず、利用の跡（応募・募集・会話・通報・ブロック）を残さない**
--   （跡があると、管理者の権限を付けるトリガー users_role_change が admin_not_allowed で断る。docs/11 の4-1）
-- - 管理者の権限は、ここでは付けない。ログインして認証アプリ（/settings/mfa）を登録・確認した後に、
--   ファイルの最後の手順で付ける（docs/11 の4-1 の付け方の手順2・3）
-- - 何度実行しても同じ（作成済みなら何もしない）。消すときは test_admin_delete.sql
-- - supabase/seed/*.sql ではないため、db reset・supabase start では流れない
-- =====================================================================

do $$
declare
  -- ↓ 実行する前に書き換える（8文字以上）
  v_password text := 'ここにパスワード';
  v_id uuid := '5eed0000-0000-4000-8000-000000000003';
begin
  if v_password = 'ここにパスワード' or char_length(v_password) < 8 then
    raise exception 'パスワードを8文字以上に書き換えてから実行してください';
  end if;
  if exists (select 1 from auth.users where id = v_id) then
    raise notice '試験用の管理用アカウントは作成済みです（何もしません）';
    return;
  end if;

  -- 登録のトリガー（private.handle_new_user）が、生年月日と同意の版から users（role = user）などを作る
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
    'seed-admin@example.com',
    extensions.crypt(v_password, extensions.gen_salt('bf')),
    now(),
    '{"provider": "email", "providers": ["email"]}',
    jsonb_build_object(
      'birthdate', '1990-04-01',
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
    jsonb_build_object('sub', v_id::text, 'email', 'seed-admin@example.com', 'email_verified', true),
    'email',
    now(),
    now(),
    now()
  );
end;
$$;

-- 作られたか（user・active・プロフィールなし のはず）
select u.role, u.status, exists (select 1 from public.profiles as p where p.user_id = u.id) as has_profile
from public.users as u
where u.id = '5eed0000-0000-4000-8000-000000000003';


-- =====================================================================
-- 管理者の権限を付ける（認証アプリを登録・確認した後に、この部分だけを選んで実行する）
--
-- 確認済みの認証アプリがあるか（verified が 1 行あるはず）：
--   select factor_type, status from auth.mfa_factors where user_id = '5eed0000-0000-4000-8000-000000000003';
--
-- 権限を付ける（条件に合わなければ admin_not_allowed で失敗し、何も変わらない）：
--   update public.users set role = 'admin' where id = '5eed0000-0000-4000-8000-000000000003';
--
-- 外す：
--   update public.users set role = 'user' where id = '5eed0000-0000-4000-8000-000000000003';
-- =====================================================================
