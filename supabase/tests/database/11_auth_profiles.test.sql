-- users・profiles・user_agreements・user_birthdates の RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 2）
-- 必ず試すこと：
--   他人のプロフィールの非公開の項目・生年月日・同意の記録が読めない／他人のプロフィールを書き換えられない／
--   管理者は get_profiles を使えない／関数を実行できるロールが06の6-1 の表どおり／
--   試験が誤りを見つけられる（わざと緩いポリシーを加えると、同じ問い合わせが他人の行を返す）
-- 利用者ごとに set local role と request.jwt.claims を設定して試す。特権（postgres）のままでは試さない
begin;

create extension if not exists pgtap with schema extensions;

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- A・B：一般（プロフィールあり）、C：管理者、D：退会処理中（プロフィールなし）、
-- E：停止中、F：同意の記録がない（登録のトリガーを通らずに作った行）
-- ---------------------------------------------------------------------
create function pg_temp.signup(p_id uuid, p_birthdate text)
  returns void
  language plpgsql
as $$
begin
  insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
  values (
    '00000000-0000-0000-0000-000000000000', p_id, 'authenticated', 'authenticated',
    p_id::text || '@example.test',
    jsonb_build_object(
      'birthdate', p_birthdate,
      'agreements', jsonb_build_object('terms', '2026-12-01', 'privacy', '2026-12-01', 'message_review', '2026-12-01')
    )
  );
end;
$$;

-- B・D は、日本時間の今日に35歳（いつ試験を動かしても 30s になるように）
do $$
declare
  v_35 text := to_char(((now() at time zone 'Asia/Tokyo')::date - interval '35 years')::date, 'YYYY-MM-DD');
begin
  perform pg_temp.signup('11111111-1111-4111-8111-111111111111', '1995-04-10');
  perform pg_temp.signup('22222222-2222-4222-8222-222222222222', v_35);
  perform pg_temp.signup('33333333-3333-4333-8333-333333333333', '1980-01-01');
  perform pg_temp.signup('44444444-4444-4444-8444-444444444444', v_35);
  perform pg_temp.signup('55555555-5555-4555-8555-555555555555', '1990-01-01');
end
$$;

insert into public.profiles (user_id, nickname, experience_level, bio, gender) values
  ('11111111-1111-4111-8111-111111111111', 'えー', 'beginner', 'Aの自己紹介', 'female'),
  ('22222222-2222-4222-8222-222222222222', 'びー', 'experienced', 'Bの自己紹介', 'male'),
  ('55555555-5555-4555-8555-555555555555', 'いー', 'beginner', null, null);

-- 管理者にできるのは、確認済みの多要素認証（TOTP）があるアカウントだけ（70_reports_admin.sql のトリガー）
insert into auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
values (gen_random_uuid(), '33333333-3333-4333-8333-333333333333', 'totp', 'verified', now(), now());
update public.users set role = 'admin' where id = '33333333-3333-4333-8333-333333333333';
update public.users set status = 'withdrawing', withdrawal_requested_at = now()
  where id = '44444444-4444-4444-8444-444444444444';
update public.users set status = 'suspended' where id = '55555555-5555-4555-8555-555555555555';
insert into public.users (id) values ('66666666-6666-4666-8666-666666666666');


-- ---------------------------------------------------------------------
-- 権限が06の6-1 の表どおり（関数の EXECUTE、スキーマの USAGE、表の権限）
-- ---------------------------------------------------------------------
select ok(
  has_schema_privilege('anon', 'private', 'USAGE')
  and has_schema_privilege('authenticated', 'private', 'USAGE')
  and has_schema_privilege('service_role', 'private', 'USAGE'),
  'private の USAGE は anon・authenticated・service_role にある（docs/13 の2-4 の B）'
);
select ok(
  not has_schema_privilege('anon', 'private', 'CREATE')
  and not has_schema_privilege('authenticated', 'private', 'CREATE')
  and not has_schema_privilege('service_role', 'private', 'CREATE'),
  'private に CREATE はない'
);
-- PR 3 の募集・PR 4 の申請・PR 5 の会話・PR 6 のブロック・PR 7 の通知・PR 8 の通報・管理の関数を含む（06の6-1。並びの規則に左右されないよう、集合で比べる）
select set_eq(
  $$select p.proname::text collate "default" from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname = 'private' and has_function_privilege('authenticated', p.oid, 'EXECUTE')$$,
  $$values ('can_read_event_location'), ('can_view_event_photo'), ('cancel_event'),
           ('create_event'), ('get_event'), ('get_my_events'), ('get_profiles'), ('has_applied_event'),
           ('has_hosted_events'), ('hide_my_event'), ('is_active_user'), ('list_events'), ('save_profile'),
           ('apply_to_event'), ('approve_application'), ('reject_application'), ('revoke_approval'),
           ('cancel_participation'), ('retract_application'), ('hide_my_participation'),
           ('list_event_applicants'), ('get_my_participations'), ('is_event_unhidden'),
           ('start_conversation'), ('send_message'), ('get_my_conversations'), ('mark_conversation_read'),
           ('is_conversation_party'), ('set_block'),
           ('get_my_notifications'), ('count_unread_notifications'), ('mark_notifications_read'),
           ('delete_notification'),
           ('submit_report'), ('admin_list_reports'), ('admin_get_report'), ('admin_get_reported_profile'),
           ('admin_get_event'), ('admin_update_report_status'), ('admin_search_users'), ('admin_get_user'),
           ('admin_suspend_user'), ('admin_unsuspend_user'), ('admin_hide_event'), ('get_withdrawal_check')$$,
  'authenticated が実行できる private の関数は、処理本体と RLS・Storage の判定だけ'
);
select set_eq(
  $$select p.proname::text collate "default" from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname = 'private' and has_function_privilege('anon', p.oid, 'EXECUTE')$$,
  $$values ('can_view_event_photo'), ('get_event'), ('list_events')$$,
  'anon が実行できる private の関数は、list_events・get_event の本体と、写真の Storage のポリシーの判定だけ'
);
select set_eq(
  $$select p.proname::text collate "default" from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname = 'private' and has_function_privilege('service_role', p.oid, 'EXECUTE')$$,
  $$values ('add_event_photo'), ('request_withdrawal'), ('finalize_withdrawal'), ('list_stalled_withdrawals'),
           ('list_orphan_photo_files'), ('purge_expired'), ('delete_unverified_users')$$,
  'service_role が実行できる private の関数は、サーバー専用の写真の記録・退会・保守（PR 9）の本体だけ'
);
select set_eq(
  $$select p.proname::text collate "default", p.prosecdef from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname = 'public' and has_function_privilege('service_role', p.oid, 'EXECUTE')$$,
  $$values ('add_event_photo', false), ('request_withdrawal', false), ('finalize_withdrawal', false),
           ('list_stalled_withdrawals', false), ('list_orphan_photo_files', false), ('purge_expired', false),
           ('delete_unverified_users', false)$$,
  'service_role が実行できる public の関数は、サーバー専用の入口（写真の記録・退会・保守）だけで、SECURITY INVOKER'
);
select set_eq(
  $$select p.proname::text collate "default", p.prosecdef from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname = 'public' and has_function_privilege('anon', p.oid, 'EXECUTE')$$,
  $$values ('get_event', false), ('list_events', false)$$,
  'anon が実行できる public の関数は list_events・get_event の入口だけで、SECURITY INVOKER'
);
select set_eq(
  $$select p.proname::text collate "default", p.prosecdef from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname = 'public' and has_function_privilege('authenticated', p.oid, 'EXECUTE')$$,
  $$values ('cancel_event', false), ('create_event', false), ('get_event', false),
           ('get_my_events', false), ('get_profiles', false), ('has_hosted_events', false),
           ('hide_my_event', false), ('list_events', false), ('save_profile', false),
           ('apply_to_event', false), ('approve_application', false), ('reject_application', false),
           ('revoke_approval', false), ('cancel_participation', false), ('retract_application', false),
           ('hide_my_participation', false), ('list_event_applicants', false), ('get_my_participations', false),
           ('start_conversation', false), ('send_message', false), ('get_my_conversations', false),
           ('mark_conversation_read', false), ('block_user', false), ('unblock_user', false),
           ('get_my_notifications', false), ('count_unread_notifications', false),
           ('mark_notifications_read', false), ('delete_notification', false),
           ('submit_report', false), ('admin_list_reports', false), ('admin_get_report', false),
           ('admin_get_reported_profile', false), ('admin_get_event', false), ('admin_update_report_status', false),
           ('admin_search_users', false), ('admin_get_user', false), ('admin_suspend_user', false),
           ('admin_unsuspend_user', false), ('admin_hide_event', false), ('get_withdrawal_check', false)$$,
  'authenticated が実行できる public の関数は入口だけで、SECURITY INVOKER'
);
select ok(
  not has_function_privilege('authenticated', 'private.age_group_of(date)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.require_member(boolean)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.require_member_of(uuid, boolean)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.require_user_read_of(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'private.require_member_of(uuid, boolean)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.handle_new_user()', 'EXECUTE'),
  '年代の計算・共通の検証・登録のトリガーは、外から実行できない'
);
select ok(
  not has_table_privilege('anon', 'private.user_birthdates', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('authenticated', 'private.user_birthdates', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'private.user_birthdates', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('anon', 'private.user_agreements', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('authenticated', 'private.user_agreements', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'private.user_agreements', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  'user_birthdates・user_agreements には、どのロールにも表の権限がない'
);
select ok(
  has_table_privilege('authenticated', 'public.users', 'SELECT')
  and has_table_privilege('authenticated', 'public.profiles', 'SELECT')
  and not has_table_privilege('authenticated', 'public.users', 'INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('authenticated', 'public.profiles', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'authenticated は users・profiles を SELECT だけできる'
);
select ok(
  not has_table_privilege('anon', 'public.users', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('anon', 'public.profiles', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.users', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.profiles', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  'anon・service_role は users・profiles に権限がない'
);
select ok(
  pg_get_function_result('public.get_profiles(uuid[])'::regprocedure) !~* 'birth'
  and pg_get_function_result('private.get_profiles(uuid[])'::regprocedure) !~* 'birth',
  'get_profiles の結果に生年月日の列はない'
);


-- ---------------------------------------------------------------------
-- 他人のメールアドレスを取得できない（06の8-1）：アプリの表・関数の結果にメールの列がなく、
-- 認証アカウントの表は利用者のロールでは読めない
-- ---------------------------------------------------------------------
select is(
  (select count(*)::int from information_schema.columns
    where table_schema in ('public', 'private') and column_name ilike '%mail%'),
  0, 'アプリの表にメールアドレスの列がない');
select is(
  (select count(*)::int from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
    where n.nspname in ('public', 'private') and exists (select 1 from unnest(p.proargnames) as a where a ilike '%mail%')),
  0, '関数の引数・結果にメールアドレスの列がない');
set local request.jwt.claims to '{"sub": "11111111-1111-4111-8111-111111111111", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select email from auth.users$$, '42501', null, 'ログイン済みは認証アカウントの表を読めない');
reset role;

-- ---------------------------------------------------------------------
-- 未ログイン（anon）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"role": "anon"}';
set local role anon;
select throws_ok($$select * from public.profiles$$, '42501', null, '未ログインは profiles を読めない');
select throws_ok($$select * from public.users$$, '42501', null, '未ログインは users を読めない');
select throws_ok(
  $$select * from public.get_profiles(array['11111111-1111-4111-8111-111111111111']::uuid[])$$,
  '42501', null, '未ログインは get_profiles を実行できない'
);
select throws_ok(
  $$select * from private.get_profiles(array['11111111-1111-4111-8111-111111111111']::uuid[])$$,
  '42501', null, '未ログインは private の処理本体を実行できない'
);
reset role;


-- ---------------------------------------------------------------------
-- 一般の利用者 A：他人の分を読めない
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "11111111-1111-4111-8111-111111111111", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select results_eq(
  $$select user_id from public.profiles$$,
  $$values ('11111111-1111-4111-8111-111111111111'::uuid)$$,
  'profiles は自分の行だけ読める'
);
select is_empty(
  $$select 1 from public.profiles where user_id = '22222222-2222-4222-8222-222222222222'$$,
  '他人の profiles を直接読めない'
);
select results_eq(
  $$select id, role from public.users$$,
  $$values ('11111111-1111-4111-8111-111111111111'::uuid, 'user'::text)$$,
  'users は自分の行だけ読める'
);
select throws_ok($$select * from private.user_birthdates$$, '42501', null,
  '生年月日（user_birthdates）を、本人を含めて読めない');
select throws_ok($$select * from private.user_agreements$$, '42501', null,
  '同意の記録（user_agreements）を、本人を含めて読めない');
select throws_ok($$select private.age_group_of('1990-01-01')$$, '42501', null,
  '年代の計算の関数を直接呼べない');
select results_eq(
  $$select user_id, nickname, experience_level, bio, gender, age_group, is_withdrawn
    from public.get_profiles(array[
      '22222222-2222-4222-8222-222222222222',
      '44444444-4444-4444-8444-444444444444',
      '99999999-9999-4999-8999-999999999999']::uuid[])
    order by user_id$$,
  $$values
    ('22222222-2222-4222-8222-222222222222'::uuid, 'びー'::text, 'experienced'::text, 'Bの自己紹介'::text, 'male'::text, '30s'::text, false),
    ('44444444-4444-4444-8444-444444444444', null, null, null, null, '30s', true)$$,
  'get_profiles は公開項目・年代・退会したかだけ返す（ない ID は返さない。プロフィールのない退会中の人は空と is_withdrawn）'
);
select throws_ok(
  format('select * from public.get_profiles(%L::uuid[])',
    (select array_agg(gen_random_uuid()) from generate_series(1, 51))),
  'P0001', 'too_many_ids', 'get_profiles は1回50件まで'
);


-- ---------------------------------------------------------------------
-- 一般の利用者 A：他人のプロフィールを書き換えられない
-- ---------------------------------------------------------------------
select throws_ok(
  $$update public.profiles set nickname = 'のっとり' where user_id = '22222222-2222-4222-8222-222222222222'$$,
  '42501', null, '他人の profiles を直接更新できない'
);
select throws_ok(
  $$update public.profiles set nickname = 'じぶん' where user_id = '11111111-1111-4111-8111-111111111111'$$,
  '42501', null, '自分の profiles も直接は更新できない（save_profile だけ）'
);
select throws_ok(
  $$insert into public.profiles (user_id, nickname, experience_level) values ('66666666-6666-4666-8666-666666666666', 'なりすまし', 'beginner')$$,
  '42501', null, 'profiles に直接追加できない'
);
select throws_ok(
  $$delete from public.profiles where user_id = '22222222-2222-4222-8222-222222222222'$$,
  '42501', null, '他人の profiles を削除できない'
);
select throws_ok(
  $$update public.users set role = 'admin' where id = '11111111-1111-4111-8111-111111111111'$$,
  '42501', null, '自分の role を変えられない'
);
select throws_ok(
  $$update private.user_birthdates set birthdate = '1970-01-01' where user_id = '11111111-1111-4111-8111-111111111111'$$,
  '42501', null, '自分の生年月日を変えられない'
);
select lives_ok(
  $$select public.save_profile('あたらしいA', 'experienced', 'よろしく', 'other')$$,
  'save_profile で自分のプロフィールを保存できる（入口 SECURITY INVOKER から private の本体を呼べる）'
);
select throws_ok(
  $$select public.save_profile('びー', 'beginner', 'Bの自己紹介', 'male', 'x')$$,
  '42883', null, 'save_profile は年代などほかの引数を受け取らない'
);

-- 不正な値
select throws_ok(
  format('select public.save_profile(%L, %L)', chr(8203) || chr(12288) || ' ' || chr(8238), 'beginner'),
  'P0001', 'invalid_profile', 'ゼロ幅の文字・全角空白・表示方向の文字だけのニックネームは断る'
);
select throws_ok($$select public.save_profile('', 'beginner')$$, 'P0001', 'invalid_profile', '空のニックネームは断る');
select throws_ok(
  $$select public.save_profile('あいうえおかきくけこさしすせそたちつてとな', 'beginner')$$,
  'P0001', 'invalid_profile', '21文字のニックネームは断る'
);
select throws_ok($$select public.save_profile('名前', 'expert')$$, 'P0001', 'invalid_profile', '選択肢にない経験は断る');
select throws_ok($$select public.save_profile('名前', 'beginner', null, 'x')$$, 'P0001', 'invalid_profile', '選択肢にない性別は断る');

-- 紛らわしいニックネーム（DB-21。画面の profileRules.test.ts と同じ例）
select throws_ok(
  format('select public.save_profile(%L, %L)', n, 'beginner'),
  'P0001', 'confusing_nickname', format('紛らわしい「%s」は断る', n)
)
from unnest(array[
  '運営', '公式アカウント', 'バレー管理者', 'サークル管理人', '事務局です', '退会したユーザー',
  '運 営', '運' || chr(12288) || '営', '運' || chr(8203) || '営',
  'admin', 'Admin', chr(65313) || chr(65316) || chr(65325) || chr(65321) || chr(65326), 'ad min',
  'Official', 'STAFF', 'moderator', 'support', 'administrator'
]) as t (n);
select lives_ok(
  format('select public.save_profile(%L, %L)', n, 'beginner'),
  format('英字の語を含むだけ・関係のない「%s」は保存できる', n)
)
from unnest(array['badminton', 'admin123', 'staffing', 'ななみ', '運動好き', '管理栄養士']) as t (n);

reset role;

select results_eq(
  $$select user_id, nickname from public.profiles order by user_id$$,
  $$values ('11111111-1111-4111-8111-111111111111'::uuid, '管理栄養士'::text),
           ('22222222-2222-4222-8222-222222222222', 'びー'),
           ('55555555-5555-4555-8555-555555555555', 'いー')$$,
  'A の操作で、他人のプロフィールは変わらない'
);


-- ---------------------------------------------------------------------
-- 管理者・停止中・同意のない人
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "33333333-3333-4333-8333-333333333333", "role": "authenticated", "aal": "aal2"}';
set local role authenticated;
select throws_ok(
  $$select * from public.get_profiles(array['11111111-1111-4111-8111-111111111111']::uuid[])$$,
  'P0001', 'not_allowed', '管理者は get_profiles を使えない（aal2 でも）'
);
select throws_ok(
  $$select public.save_profile('かんり', 'beginner')$$,
  'P0001', 'not_allowed', '管理者は save_profile を使えない（一般の操作をしない）'
);
reset role;

set local request.jwt.claims to '{"sub": "55555555-5555-4555-8555-555555555555", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok(
  $$select * from public.get_profiles(array['11111111-1111-4111-8111-111111111111']::uuid[])$$,
  'P0001', 'not_allowed', '停止中の人は get_profiles を使えない'
);
select throws_ok(
  $$select public.save_profile('いー2', 'beginner')$$,
  'P0001', 'not_allowed', '停止中の人は save_profile を使えない'
);
select is_empty($$select 1 from public.profiles$$, '停止中の人は自分の profiles も読めない（active のみ）');
select results_eq(
  $$select status from public.users$$, $$values ('suspended'::text)$$,
  '停止中の人も users の自分の行は読める'
);
reset role;

set local request.jwt.claims to '{"sub": "66666666-6666-4666-8666-666666666666", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok(
  $$select public.save_profile('どういなし', 'beginner')$$,
  'P0001', 'agreement_required', '現在の版に同意していない人は save_profile を使えない'
);
reset role;

set local request.jwt.claims to '{"role": "authenticated"}';
set local role authenticated;
select throws_ok(
  $$select public.save_profile('なし', 'beginner')$$,
  'P0001', 'auth_required', 'JWT に sub がなければ save_profile を使えない'
);
reset role;


-- ---------------------------------------------------------------------
-- トリガー（変更しない列・追加だけの表・状態の変化）
-- ---------------------------------------------------------------------
select throws_ok(
  $$update public.profiles set created_at = now() - interval '1 day' where user_id = '22222222-2222-4222-8222-222222222222'$$,
  'P0001', 'immutable_column', 'profiles の created_at は変えられない'
);
select throws_ok(
  $$update public.users set id = gen_random_uuid() where id = '22222222-2222-4222-8222-222222222222'$$,
  'P0001', 'immutable_column', 'users の id は変えられない'
);
select throws_ok(
  $$update private.user_agreements set version = '2027-01-01' where user_id = '22222222-2222-4222-8222-222222222222'$$,
  'P0001', 'update_not_allowed', '同意の記録は更新できない（追加だけ）'
);
select throws_ok(
  $$update public.users set status = 'withdrawn', withdrawal_requested_at = now(), withdrawn_at = now()
    where id = '22222222-2222-4222-8222-222222222222'$$,
  'P0001', 'invalid_status_change', 'active から withdrawn へは直接変えられない'
);
select throws_ok(
  $$update public.users set status = 'active', withdrawal_requested_at = null
    where id = '44444444-4444-4444-8444-444444444444'$$,
  'P0001', 'invalid_status_change', 'withdrawing から active へは戻せない'
);


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩いポリシーを加えると、上の「他人の profiles を直接読めない」と同じ問い合わせが、
-- 他人の行を返す（＝ポリシーを緩める誤りがあれば、上の試験が失敗する）
-- ---------------------------------------------------------------------
create policy zz_loose_profiles on public.profiles for select to authenticated using (true);
set local request.jwt.claims to '{"sub": "11111111-1111-4111-8111-111111111111", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select isnt_empty(
  $$select 1 from public.profiles where user_id = '22222222-2222-4222-8222-222222222222'$$,
  '緩いポリシーでは、他人の profiles が読める（試験が誤りを見つけられる）'
);
reset role;

select * from finish();

rollback;
