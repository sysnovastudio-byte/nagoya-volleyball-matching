-- 通報・管理の RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 8。docs/06 の4-1・4-10・4-12・5-9・6-3・8-4・14-5〜14-7、docs/11 の4-1〜4-5）
-- 必ず試すこと：
--   利用者は通報の一覧・他人の通報・管理の記録を読めない／aal2 でない管理者・一般の利用者は管理の関数を使えない／
--   非表示で中止と通知が1回だけ起きる／停止で応募・参加が取り消される／停止中の人は応募・送信・通報できない／
--   自分で自分を管理者にできない／管理者は応募・送信・通報できない／
--   試験が誤りを見つけられる（わざと緩くすると、上の「読めない」「使えない」が成り立たなくなる）
-- 同時の操作は supabase/tests/concurrency/reports_admin.mjs で行う（1つのトランザクションでは試せないため）
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- 01 H：主催者、02 P：参加者、03 Q：参加者、04 R：通報する人、05 N：プロフィールなし、06 A：管理者、
-- 07 S：停止中、08 W：退会の手続き中、09 T：停止される人、10 X：管理者の権限の試験用（プロフィールなし）
-- e01：H の開催前（P 承認済み・Q 承認待ち）、e02：H の終了した募集、e03：T の開催前（P 承認待ち・Q 承認済み）、
-- e04：H の開催前（T 承認済み）、e05：H の開催前（T 承認待ち）、e06：H の開催中（T 承認済み）
-- c01：e01 の H と R の会話（m01 は H、m02 は R が送った）、c02：e01 の H と T の会話
-- ---------------------------------------------------------------------
create function pg_temp.uid(p_n integer)
  returns uuid
  language sql
as $$
  select ('aaaaaaaa-0000-4000-8000-0000000000' || lpad(p_n::text, 2, '0'))::uuid;
$$;

create function pg_temp.signup(p_n integer)
  returns void
  language plpgsql
as $$
begin
  insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
  values (
    '00000000-0000-0000-0000-000000000000', pg_temp.uid(p_n), 'authenticated', 'authenticated',
    pg_temp.uid(p_n)::text || '@example.test',
    jsonb_build_object(
      'birthdate', '1990-01-01',
      'agreements', jsonb_build_object('terms', '2026-12-01', 'privacy', '2026-12-01', 'message_review', '2026-12-01')
    )
  );
end;
$$;

create function pg_temp.mfa(p_n integer, p_status text)
  returns void
  language sql
as $$
  insert into auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
  values (gen_random_uuid(), pg_temp.uid(p_n), 'totp', p_status::auth.factor_status, now(), now());
$$;

create function pg_temp.event(p_id uuid, p_host integer, p_starts_at timestamptz)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, description, starts_at, ends_at, municipality, ward, target_levels, capacity, fee,
    client_request_id
  )
  values (
    p_id, pg_temp.uid(p_host), 'バレー ' || left(p_id::text, 8), '説明 ' || left(p_id::text, 8), p_starts_at,
    p_starts_at + interval '2 hours', 'nagoya', 'naka', array['beginner'], 10, 500, gen_random_uuid()
  );
  insert into public.event_locations (event_id, address) values (p_id, '名古屋市中区 秘密の住所 1-1');
end;
$$;

-- 申請を作る（承認済みは pending から変える。トリガーの順序に合わせる）
create function pg_temp.app(p_event uuid, p_n integer, p_status text)
  returns void
  language plpgsql
as $$
begin
  insert into public.event_participants (event_id, host_id, user_id, attempt_no, status)
  select e.id, e.host_id, pg_temp.uid(p_n), 1, 'pending' from public.events as e where e.id = p_event;
  if p_status = 'approved' then
    update public.event_participants set status = 'approved', decided_at = now()
    where event_id = p_event and user_id = pg_temp.uid(p_n);
  end if;
end;
$$;

-- 利用者を切り替える。続けて set local role authenticated を打つ
create function pg_temp.as_user(p_n integer, p_aal text default 'aal1')
  returns void
  language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object(
    'sub', pg_temp.uid(p_n), 'role', 'authenticated', 'aal', p_aal
  )::text, true);
end;
$$;

-- 通報の ID を t.<名前> に入れる（postgres で求める）
create function pg_temp.keep_report(p_name text, p_reporter integer, p_target uuid)
  returns void
  language sql
as $$
  select set_config('t.' || p_name, (
    select r.id::text from private.reports as r
    where r.reporter_id = pg_temp.uid(p_reporter) and p_target in (r.reported_user_id, r.event_id, r.message_id)
    order by r.created_at desc limit 1
  ), true);
$$;

-- 受け取った人ごとの、ある募集の通知の種類と件数（postgres で数える）
create function pg_temp.notes(p_n integer, p_event uuid)
  returns table (type text, n bigint)
  language sql
as $$
  select n.type, count(*) from public.notifications as n
  where n.user_id = pg_temp.uid(p_n) and n.event_id = p_event
  group by n.type order by n.type;
$$;

do $$
declare
  i integer;
begin
  for i in 1..10 loop
    perform pg_temp.signup(i);
  end loop;
end
$$;

insert into public.profiles (user_id, nickname, experience_level, bio, gender) values
  (pg_temp.uid(1), 'Host Taro', 'experienced', 'H の自己紹介', 'male'),
  (pg_temp.uid(2), 'ぴー', 'beginner', null, null),
  (pg_temp.uid(3), 'きゅー', 'beginner', null, null),
  (pg_temp.uid(4), 'あーる', 'beginner', null, null),
  (pg_temp.uid(7), 'えす', 'beginner', null, null),
  (pg_temp.uid(9), 'てぃー', 'beginner', 'T の自己紹介', 'female');

select pg_temp.mfa(6, 'verified');
update public.users set role = 'admin' where id = pg_temp.uid(6);
update public.users set status = 'suspended' where id = pg_temp.uid(7);
update public.users set status = 'withdrawing', withdrawal_requested_at = now() where id = pg_temp.uid(8);

select pg_temp.event('eeeeeeee-0000-4000-8000-000000000001', 1, now() + interval '3 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000002', 1, now() - interval '2 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000003', 9, now() + interval '3 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000004', 1, now() + interval '4 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000005', 1, now() + interval '5 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000006', 1, now() - interval '1 hour');

select pg_temp.app('eeeeeeee-0000-4000-8000-000000000001', 2, 'approved');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000001', 3, 'pending');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000003', 2, 'pending');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000003', 3, 'approved');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000004', 9, 'approved');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000005', 9, 'pending');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000006', 9, 'approved');

insert into public.conversations (id, event_id, host_id, inquirer_id, started_by) values
  ('cccccccc-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', pg_temp.uid(1), pg_temp.uid(4), pg_temp.uid(4)),
  ('cccccccc-0000-4000-8000-000000000002', 'eeeeeeee-0000-4000-8000-000000000001', pg_temp.uid(1), pg_temp.uid(9), pg_temp.uid(9));
insert into public.messages (id, conversation_id, sender_id, body, client_request_id) values
  ('dddddddd-0000-4000-8000-000000000001', 'cccccccc-0000-4000-8000-000000000001', pg_temp.uid(1), 'H の本文', gen_random_uuid()),
  ('dddddddd-0000-4000-8000-000000000002', 'cccccccc-0000-4000-8000-000000000001', pg_temp.uid(4), 'R の本文', gen_random_uuid());


-- ---------------------------------------------------------------------
-- 権限：表は関数だけが扱う。入口は authenticated だけ
-- ---------------------------------------------------------------------
select ok(
  not has_table_privilege('authenticated', 'private.reports', 'SELECT, INSERT, UPDATE, DELETE')
  and not has_table_privilege('anon', 'private.reports', 'SELECT, INSERT, UPDATE, DELETE')
  and not has_table_privilege('service_role', 'private.reports', 'SELECT, INSERT, UPDATE, DELETE')
  and not has_table_privilege('authenticated', 'private.moderation_actions', 'SELECT, INSERT, UPDATE, DELETE')
  and not has_table_privilege('anon', 'private.moderation_actions', 'SELECT, INSERT, UPDATE, DELETE')
  and not has_table_privilege('service_role', 'private.moderation_actions', 'SELECT, INSERT, UPDATE, DELETE'),
  'reports・moderation_actions はどのロールも直接扱えない'
);
select ok(
  not has_table_privilege('authenticated', 'public.users', 'UPDATE')
  and not has_table_privilege('service_role', 'public.users', 'UPDATE'),
  'users を更新できるロールがない（role を変えられない）'
);
select ok(
  (select bool_and(
     has_function_privilege('authenticated', f, 'EXECUTE')
     and not has_function_privilege('anon', f, 'EXECUTE')
     and not has_function_privilege('service_role', f, 'EXECUTE'))
   from unnest(array[
     'public.submit_report(text, uuid, text, text)',
     'public.admin_list_reports(text, integer, integer)',
     'public.admin_get_report(uuid)',
     'public.admin_get_reported_profile(uuid)',
     'public.admin_get_event(uuid)',
     'public.admin_update_report_status(uuid, text, text)',
     'public.admin_search_users(text)',
     'public.admin_get_user(uuid)',
     'public.admin_suspend_user(uuid, text, text, uuid)',
     'public.admin_unsuspend_user(uuid, text)',
     'public.admin_hide_event(uuid, text, text)'
   ]) as f),
  '入口は authenticated だけが実行できる'
);
select ok(
  (select bool_and(not has_function_privilege(r, f, 'EXECUTE'))
   from unnest(array[
     'private.require_admin()',
     'private.check_user_role_change()',
     'private.admin_event_view(uuid)',
     'private.admin_profile_view(uuid)',
     'private.suspension_impact(uuid, timestamp with time zone)'
   ]) as f
   cross join unnest(array['anon', 'authenticated', 'service_role']) as r),
  '内部の部品は外から実行できない'
);


-- ---------------------------------------------------------------------
-- submit_report
-- ---------------------------------------------------------------------
set local role anon;
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'harassment')$$,
  '42501', null, '未ログインは通報できない');
reset role;

select pg_temp.as_user(4);
set local role authenticated;
select lives_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'harassment', '補足')$$,
  'R が H を通報する');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'already_reported', '同じ対象への対応が終わっていない通報は重ねられない');
select lives_ok($$select public.submit_report('event', 'eeeeeeee-0000-4000-8000-000000000001', 'false_information')$$,
  'R が e01 を通報する');
select lives_ok($$select public.submit_report('message', 'dddddddd-0000-4000-8000-000000000001', 'dating')$$,
  'R が会話の相手のメッセージを通報する');
select throws_ok($$select public.submit_report('message', 'dddddddd-0000-4000-8000-000000000002', 'dating')$$,
  'P0001', 'report_target_not_found', '自分のメッセージは通報できない');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000004', 'other')$$,
  'P0001', 'report_target_not_found', '自分自身は通報できない');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000008', 'other')$$,
  'P0001', 'report_target_not_found', '退会した人（プロフィールなし）は通報できない（DB-30）');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000006', 'other')$$,
  'P0001', 'report_target_not_found', '管理者は通報の対象にならない');
select throws_ok($$select public.submit_report('event', 'eeeeeeee-0000-4000-8000-000000000002', 'other')$$,
  'P0001', 'report_target_not_found', '見られない募集（終了し、申請していない）は通報できない');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000099', 'other')$$,
  'P0001', 'report_target_not_found', 'ない利用者は通報できない');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000002', 'spam')$$,
  'P0001', 'invalid_argument', '決めた理由のほかは断る');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000002', 'other', repeat('あ', 501))$$,
  'P0001', 'invalid_argument', '補足は500文字まで');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000002', 'other', '　 ')$$,
  'P0001', 'invalid_argument', '空白だけの補足は断る');
select throws_ok($$select public.submit_report('post', 'aaaaaaaa-0000-4000-8000-000000000002', 'other')$$,
  'P0001', 'invalid_argument', '対象の種類は利用者・募集・メッセージだけ');
select throws_ok($$select count(*) from private.reports$$, '42501', null, '通報者も通報の表を読めない');
select throws_ok($$select count(*) from private.moderation_actions$$, '42501', null, '利用者は措置の記録を読めない');
select throws_ok(
  $$insert into private.reports (reporter_id, subject_user_id, reported_user_id, reason, status, snapshot, snapshot_version)
    values ('aaaaaaaa-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000002',
      'aaaaaaaa-0000-4000-8000-000000000002', 'other', 'open', '{}', 1)$$,
  '42501', null, '通報を直接作れない（控えを改ざんできない）');
reset role;

select pg_temp.as_user(2);
set local role authenticated;
select throws_ok($$select public.submit_report('message', 'dddddddd-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'report_target_not_found', '当事者でない会話のメッセージは通報できない');
reset role;

select pg_temp.keep_report('r_user', 4, 'aaaaaaaa-0000-4000-8000-000000000001');
select pg_temp.keep_report('r_event', 4, 'eeeeeeee-0000-4000-8000-000000000001');
select pg_temp.keep_report('r_message', 4, 'dddddddd-0000-4000-8000-000000000001');
select results_eq(
  $$select subject_user_id, status, snapshot from private.reports where id = current_setting('t.r_user')::uuid$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'open'::text,
    '{"kind": "user", "nickname": "Host Taro", "bio": "H の自己紹介"}'::jsonb)$$,
  '利用者の通報：通報された人・状態・控え（ニックネームと自己紹介だけ）'
);
select results_eq(
  $$select subject_user_id, snapshot from private.reports where id = current_setting('t.r_event')::uuid$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid,
    '{"kind": "event", "title": "バレー eeeeeeee", "description": "説明 eeeeeeee"}'::jsonb)$$,
  '募集の通報：通報された人は主催者。控えはタイトルと説明だけ（住所を含まない）'
);
select results_eq(
  $$select subject_user_id, snapshot from private.reports where id = current_setting('t.r_message')::uuid$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid, '{"kind": "message", "body": "H の本文"}'::jsonb)$$,
  'メッセージの通報：通報された人は送信者。控えはそのメッセージの本文だけ（M-05）'
);
select is((select count(*) from public.notifications), 0::bigint, '通報しても、だれにも通知しない（相手に知らせない）');

-- 未登録（プロフィールなし）も通報できる（SD-14）。停止中・退会中・管理者はできない
select pg_temp.as_user(5);
set local role authenticated;
select lives_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  'プロフィールのない人も通報できる');
reset role;
select pg_temp.as_user(7);
set local role authenticated;
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'not_allowed', '停止中の人は通報できない');
reset role;
select pg_temp.as_user(8);
set local role authenticated;
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'not_allowed', '退会の手続き中の人は通報できない');
reset role;
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'not_allowed', '管理者は通報できない');
reset role;

-- 1日10件まで。24時間より前の通報は数えない（Q の過去の通報：直近24時間に9件、25時間前に1件。created_at は変えられないため作るときに決める）
insert into private.reports (reporter_id, subject_user_id, reported_user_id, reason, status, snapshot, snapshot_version, handled_at, created_at)
select pg_temp.uid(3), pg_temp.uid(1), pg_temp.uid(1), 'other', 'dismissed', '{}', 1, now(),
  case when i = 1 then now() - interval '25 hours' else now() end
from generate_series(1, 10) as g (i);
select pg_temp.as_user(3);
set local role authenticated;
select lives_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  '24時間より前の通報は数えない（直近は10件目）');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000002', 'other')$$,
  'P0001', 'rate_limited', '24時間に10件を超えて通報できない');
reset role;


-- ---------------------------------------------------------------------
-- 管理者の確かめ（require_admin）：aal2 でない管理者・一般の利用者は、どの管理の関数も使えない
-- ---------------------------------------------------------------------
select set_config('t.calls', jsonb_build_array(
  $q$select public.admin_list_reports()$q$,
  $q$select public.admin_get_report(current_setting('t.r_user')::uuid)$q$,
  $q$select public.admin_get_reported_profile(current_setting('t.r_user')::uuid)$q$,
  $q$select public.admin_get_event('eeeeeeee-0000-4000-8000-000000000001')$q$,
  $q$select public.admin_update_report_status(current_setting('t.r_user')::uuid, 'in_progress')$q$,
  $q$select * from public.admin_search_users('host')$q$,
  $q$select public.admin_get_user('aaaaaaaa-0000-4000-8000-000000000001')$q$,
  $q$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000002', 'other', '補足')$q$,
  $q$select public.admin_unsuspend_user('aaaaaaaa-0000-4000-8000-000000000007', '補足')$q$,
  $q$select public.admin_hide_event(current_setting('t.r_event')::uuid, 'other')$q$
)::text, true);

-- 呼び出しごとの失敗のコード（成功したら ok）を t.errs に入れる。今の利用者（authenticated）で動かす。
-- 成功した呼び出しの変更は、そのつど取り消す（P0002）
create function pg_temp.distinct_errors()
  returns text
  language sql
as $$
  select string_agg(distinct x, ',') from unnest(string_to_array(current_setting('t.errs'), ',')) as x;
$$;

select pg_temp.as_user(6, 'aal1');
set local role authenticated;
do $$
declare
  v_sql text;
  v_errs text[] := '{}';
begin
  for v_sql in select jsonb_array_elements_text(current_setting('t.calls')::jsonb) loop
    begin
      execute v_sql;
      v_errs := v_errs || 'ok'::text;
      raise exception using errcode = 'P0002', message = 'rollback';
    exception
      when sqlstate 'P0002' then null;
      when others then v_errs := v_errs || sqlerrm;
    end;
  end loop;
  perform set_config('t.errs', array_to_string(v_errs, ','), true);
end
$$;
reset role;
select is(pg_temp.distinct_errors(), 'mfa_required', 'aal1 の管理者は、どの管理の関数も使えない（mfa_required）');

select pg_temp.as_user(4, 'aal2');
set local role authenticated;
do $$
declare
  v_sql text;
  v_errs text[] := '{}';
begin
  for v_sql in select jsonb_array_elements_text(current_setting('t.calls')::jsonb) loop
    begin
      execute v_sql;
      v_errs := v_errs || 'ok'::text;
      raise exception using errcode = 'P0002', message = 'rollback';
    exception
      when sqlstate 'P0002' then null;
      when others then v_errs := v_errs || sqlerrm;
    end;
  end loop;
  perform set_config('t.errs', array_to_string(v_errs, ','), true);
end
$$;
reset role;
select is(pg_temp.distinct_errors(), 'not_allowed', '一般の利用者は、aal2 でもどの管理の関数も使えない（not_allowed）');

select pg_temp.as_user(7, 'aal2');
set local role authenticated;
do $$
declare
  v_sql text;
  v_errs text[] := '{}';
begin
  for v_sql in select jsonb_array_elements_text(current_setting('t.calls')::jsonb) loop
    begin
      execute v_sql;
      v_errs := v_errs || 'ok'::text;
      raise exception using errcode = 'P0002', message = 'rollback';
    exception
      when sqlstate 'P0002' then null;
      when others then v_errs := v_errs || sqlerrm;
    end;
  end loop;
  perform set_config('t.errs', array_to_string(v_errs, ','), true);
end
$$;
reset role;
select is(pg_temp.distinct_errors(), 'not_allowed', '停止中の利用者も使えない');

set local role anon;
select throws_ok($$select public.admin_list_reports()$$, '42501', null, '未ログインは管理の関数を呼べない');
reset role;
select is((select count(*) from private.moderation_actions), 0::bigint, '断った操作は記録を残さない');
select is((select status from public.users where id = pg_temp.uid(2)), 'active', '断った停止は状態を変えない');

-- 管理者は一般の操作（応募・送信）もできない
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'not_allowed', '管理者は応募できない');
select throws_ok($$select public.send_message('cccccccc-0000-4000-8000-000000000001', 'こんにちは', gen_random_uuid())$$,
  'P0001', null, '管理者は送信できない');
select is((select count(*) from public.messages where sender_id = 'aaaaaaaa-0000-4000-8000-000000000006'), 0::bigint,
  '管理者のメッセージはない');
-- 管理者は控え以外のメッセージを取得できない（06の14-8）
select is((select count(*) from public.messages), 0::bigint, '管理者は表から会話のメッセージを読めない');
select is((select count(*) from public.conversations), 0::bigint, '管理者は表から会話を読めない');
select throws_ok($$select * from public.get_my_conversations()$$, 'P0001', 'not_allowed', '管理者は会話の一覧も使えない');
reset role;
select ok((select count(*) from public.messages) > 0, '（前提）メッセージがある');


-- ---------------------------------------------------------------------
-- 管理者の閲覧（aal2）
-- ---------------------------------------------------------------------
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select is((public.admin_list_reports() ->> 'open_count')::integer, 5, '未対応の件数（通報が5件）');
select is(jsonb_array_length(public.admin_list_reports('dismissed') -> 'reports'), 10,
  '状態で絞り込める（対応不要の10件）');
select is((public.admin_list_reports('dismissed') ->> 'open_count')::integer, 5,
  '未対応の件数は、絞り込みによらない');
select throws_ok($$select public.admin_list_reports('closed')$$, 'P0001', 'invalid_argument', 'ない状態は断る');
select throws_ok($$select public.admin_list_reports(null, 51)$$, 'P0001', 'invalid_argument', '1回50件まで');
select ok(
  not exists (
    select 1 from jsonb_array_elements(public.admin_list_reports() -> 'reports') as x (item)
    where x.item ? 'reporter_id' or x.item ? 'snapshot'
  ),
  '一覧は通報した人を返さない'
);

select is(public.admin_get_report(current_setting('t.r_message')::uuid) -> 'snapshot',
  '{"kind": "message", "body": "H の本文"}'::jsonb, 'メッセージは通報時の控えだけを見られる');
select ok(not (public.admin_get_report(current_setting('t.r_message')::uuid) ?| array['reporter_id', 'conversation_id', 'message_id']),
  '通報した人・会話・メッセージの ID を返さない');
select is(public.admin_get_report(current_setting('t.r_message')::uuid) -> 'subject',
  '{"user_id": "aaaaaaaa-0000-4000-8000-000000000001", "nickname": "Host Taro", "status": "active"}'::jsonb,
  '通報された人のニックネームと状態');
select is(public.admin_get_report(current_setting('t.r_user')::uuid) -> 'profile',
  '{"nickname": "Host Taro", "experience_level": "experienced", "bio": "H の自己紹介"}'::jsonb,
  '利用者の通報：プロフィールはニックネーム・経験レベル・自己紹介だけ（年代・性別を返さない）');
select is(public.admin_get_reported_profile(current_setting('t.r_user')::uuid),
  '{"nickname": "Host Taro", "experience_level": "experienced", "bio": "H の自己紹介"}'::jsonb,
  'admin_get_reported_profile も同じ範囲');
select is(public.admin_get_report(current_setting('t.r_event')::uuid) -> 'event' ->> 'state', 'open',
  '募集の通報：今の募集の状態');
select ok(position('秘密の住所' in public.admin_get_report(current_setting('t.r_event')::uuid)::text) = 0
  and position('秘密の住所' in public.admin_get_event('eeeeeeee-0000-4000-8000-000000000002')::text) = 0,
  '管理者にも住所を返さない（終了した募集を含む）');
select is(public.admin_get_event('eeeeeeee-0000-4000-8000-000000000002') ->> 'state', 'ended',
  '終了した募集も見られる');
select is(public.admin_get_report('ffffffff-0000-4000-8000-000000000001'), null, 'ない通報は null');

select results_eq($$select user_id, nickname, status from public.admin_search_users('ＨＯＳＴｔａ')$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'Host Taro'::text, 'active'::text)$$,
  'ニックネームの部分一致（全角・半角、大文字・小文字、空白の違いを無視）');
select results_eq($$select nickname from public.admin_search_users('え')$$, $$values ('えす'::text)$$,
  '停止中の人も出る');
select throws_ok($$select * from public.admin_search_users('　')$$, 'P0001', 'invalid_argument', '空の検索は断る');
select is(public.admin_get_user('aaaaaaaa-0000-4000-8000-000000000006'), null, '管理者は利用者として返さない');
select is(public.admin_get_user('aaaaaaaa-0000-4000-8000-000000000009') -> 'suspension_impact',
  '{"cancelled_participations": 1, "retracted_applications": 1, "cancelled_events": 1}'::jsonb,
  '停止で取り消すものの件数（開催中の参加は数えない）');
reset role;


-- ---------------------------------------------------------------------
-- 通報の状態（admin_update_report_status）
-- ---------------------------------------------------------------------
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$select public.admin_update_report_status(current_setting('t.r_user')::uuid, 'resolved')$$,
  'P0001', 'invalid_status', '未対応から対応済みには進めない');
select lives_ok($$select public.admin_update_report_status(current_setting('t.r_user')::uuid, 'in_progress')$$,
  '対応中にする');
select lives_ok($$select public.admin_update_report_status(current_setting('t.r_user')::uuid, 'resolved', '注意した')$$,
  '対応済みにする');
select throws_ok($$select public.admin_update_report_status(current_setting('t.r_user')::uuid, 'in_progress')$$,
  'P0001', 'invalid_status', '終わった通報は戻せない');
select throws_ok($$select public.admin_update_report_status(current_setting('t.r_user')::uuid, 'open')$$,
  'P0001', 'invalid_argument', '未対応には戻せない');
select throws_ok($$select public.admin_update_report_status('ffffffff-0000-4000-8000-000000000001', 'in_progress')$$,
  'P0001', 'report_not_found', 'ない通報');
reset role;
select results_eq(
  $$select status, handled_by, handled_at is not null, resolution_note from private.reports
    where id = current_setting('t.r_user')::uuid$$,
  $$values ('resolved'::text, 'aaaaaaaa-0000-4000-8000-000000000006'::uuid, true, '注意した'::text)$$,
  '対応した管理者・日時・対応の記録が残る'
);
select throws_ok($$update private.reports set status = 'open', handled_at = null where id = current_setting('t.r_user')::uuid$$,
  'P0001', 'invalid_status_change', '運営者が直接変えても、状態の順序は守られる');
select throws_ok($$update private.reports set snapshot = '{}' where id = current_setting('t.r_user')::uuid$$,
  'P0001', 'immutable_column', '控えは変えられない');
-- 終わったので、R は同じ対象を再び通報できる
select pg_temp.as_user(4);
set local role authenticated;
select lives_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  '対応が終わった後は、同じ対象を再び通報できる');
reset role;


-- ---------------------------------------------------------------------
-- 利用停止（admin_suspend_user）
-- ---------------------------------------------------------------------
select pg_temp.as_user(4);
set local role authenticated;
select lives_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000009', 'harassment')$$,
  'R が T を通報する');
reset role;
select pg_temp.keep_report('r_t', 4, 'aaaaaaaa-0000-4000-8000-000000000009');

select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000009', 'harassment', null)$$,
  'P0001', 'invalid_argument', '補足がなければ停止できない');
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000009', 'harassment', '  ')$$,
  'P0001', 'invalid_argument', '空白だけの補足では停止できない');
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000009', null, '補足')$$,
  'P0001', 'invalid_argument', '理由の分類がなければ停止できない');
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000009', 'harassment', '補足',
    current_setting('t.r_user')::uuid)$$,
  'P0001', 'invalid_argument', '別の人への通報を、きっかけにできない');
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000006', 'other', '補足')$$,
  'P0001', 'user_not_found', '管理者（自分を含む）は停止できない');
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000007', 'other', '補足')$$,
  'P0001', 'invalid_status', 'すでに停止中の人は停止できない');
select is(
  public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000009', 'harassment', '繰り返しの迷惑行為',
    current_setting('t.r_t')::uuid),
  '{"cancelled_participations": 1, "retracted_applications": 1, "cancelled_events": 1}'::jsonb,
  'T を停止する。取り消した件数を返す'
);
select throws_ok($$select public.admin_suspend_user('aaaaaaaa-0000-4000-8000-000000000009', 'harassment', '補足')$$,
  'P0001', 'invalid_status', '二重に停止できない');
reset role;

select is((select status from public.users where id = pg_temp.uid(9)), 'suspended', 'T は停止中');
select results_eq(
  $$select action, reason_code, event_id, report_id from private.moderation_actions
    where target_user_id = 'aaaaaaaa-0000-4000-8000-000000000009' order by id$$,
  $$values ('suspend'::text, 'harassment'::text, null::uuid, current_setting('t.r_t')::uuid),
    ('cancel_event_by_suspension', 'harassment', 'eeeeeeee-0000-4000-8000-000000000003'::uuid, current_setting('t.r_t')::uuid)$$,
  '停止と、主催する募集の中止を記録する（二重の停止は記録しない）'
);
select results_eq(
  $$select e.id, ep.status from public.event_participants as ep join public.events as e on e.id = ep.event_id
    where ep.user_id = 'aaaaaaaa-0000-4000-8000-000000000009' order by e.id$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000004'::uuid, 'cancelled'::text),
    ('eeeeeeee-0000-4000-8000-000000000005'::uuid, 'retracted'::text),
    ('eeeeeeee-0000-4000-8000-000000000006'::uuid, 'approved'::text)$$,
  '開催前の参加はキャンセル、承認待ちは取り下げ。開催中の参加は変えない'
);
select is((select status from public.events where id = 'eeeeeeee-0000-4000-8000-000000000003'), 'cancelled',
  'T が主催する開催前の募集は中止');
select results_eq($$select * from pg_temp.notes(1, 'eeeeeeee-0000-4000-8000-000000000004')$$,
  $$values ('participation_cancelled'::text, 1::bigint)$$, '主催者に参加のキャンセルが1件');
select is_empty($$select * from pg_temp.notes(1, 'eeeeeeee-0000-4000-8000-000000000005')$$,
  '承認待ちの取り下げは通知しない');
select results_eq($$select * from pg_temp.notes(2, 'eeeeeeee-0000-4000-8000-000000000003')$$,
  $$values ('event_cancelled'::text, 1::bigint)$$, 'T の募集の承認待ちの P に中止が1件');
select results_eq($$select * from pg_temp.notes(3, 'eeeeeeee-0000-4000-8000-000000000003')$$,
  $$values ('event_cancelled'::text, 1::bigint)$$, 'T の募集の承認済みの Q に中止が1件');
select is((select count(*) from public.notifications where user_id = pg_temp.uid(9)), 0::bigint,
  '停止された人には通知しない');
select is((select count(*) from public.notifications where type not in ('participation_cancelled', 'event_cancelled')),
  0::bigint, '停止を示す種類の通知はない（通常のキャンセル・中止と同じ）');

-- 停止中にできないこと（応募・送信・通報・ブロック・プロフィールの保存・会話の開始）。自分の状態は読める
select pg_temp.as_user(9);
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'not_allowed', '停止中の人は応募できない');
select throws_ok($$select public.send_message('cccccccc-0000-4000-8000-000000000002', 'こんにちは', gen_random_uuid())$$,
  'P0001', null, '停止中の人は送信できない');
select throws_ok($$select public.submit_report('user', 'aaaaaaaa-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'not_allowed', '停止中の人は通報できない');
select throws_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000001')$$,
  'P0001', 'not_allowed', '停止中の人はブロックできない');
select results_eq($$select status from public.users$$, $$values ('suspended'::text)$$,
  '停止中の人も自分の状態は読める');
select is_empty($$select 1 from public.event_locations$$, '停止中の人は住所を読めない');
select is_empty($$select 1 from public.conversations$$, '停止中の人は会話を読めない');
reset role;
select is((select count(*) from public.messages where sender_id = pg_temp.uid(9)), 0::bigint, '停止中の人のメッセージはない');

-- 解除（admin_unsuspend_user）
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$select public.admin_unsuspend_user('aaaaaaaa-0000-4000-8000-000000000009', null)$$,
  'P0001', 'invalid_argument', '補足がなければ解除できない');
select lives_ok($$select public.admin_unsuspend_user('aaaaaaaa-0000-4000-8000-000000000009', '確認のうえ解除')$$,
  'T の停止を解除する');
select throws_ok($$select public.admin_unsuspend_user('aaaaaaaa-0000-4000-8000-000000000009', '補足')$$,
  'P0001', 'invalid_status', '停止中でない人は解除できない');
select is(public.admin_get_user('aaaaaaaa-0000-4000-8000-000000000009') -> 'actions' -> 0 ->> 'action', 'unsuspend',
  '措置の履歴は新しい順');
reset role;
select is((select status from public.users where id = pg_temp.uid(9)), 'active', '解除で利用中に戻る');
select results_eq(
  $$select (select status from public.events where id = 'eeeeeeee-0000-4000-8000-000000000003'),
    (select status from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000004'
       and user_id = 'aaaaaaaa-0000-4000-8000-000000000009')$$,
  $$values ('cancelled'::text, 'cancelled'::text)$$,
  '解除しても、中止した募集・取り消した参加は戻らない'
);

-- 措置の記録は追加だけ
select throws_ok($$update private.moderation_actions set reason_note = '書き換え'$$,
  'P0001', 'update_not_allowed', '措置の記録を書き換えられない');
select throws_ok($$delete from private.moderation_actions$$,
  'P0001', 'update_not_allowed', '措置の記録を消せない');


-- ---------------------------------------------------------------------
-- 募集の非表示（admin_hide_event）：開催前は同時に中止。通知は1回だけ。戻せない
-- ---------------------------------------------------------------------
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$select public.admin_hide_event(current_setting('t.r_t')::uuid, 'other')$$,
  'P0001', 'invalid_argument', '募集の通報でなければ非表示にできない');
select throws_ok($$select public.admin_hide_event('ffffffff-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'report_not_found', 'ない通報');
select throws_ok($$select public.admin_hide_event(current_setting('t.r_event')::uuid, null)$$,
  'P0001', 'invalid_argument', '理由の分類がなければ非表示にできない');
select is(public.admin_get_event('eeeeeeee-0000-4000-8000-000000000001') ->> 'cancels_on_hide', 'true',
  '開催前の募集は、非表示と同時に中止になると示す');
select lives_ok($$select public.admin_hide_event(current_setting('t.r_event')::uuid, 'false_information', '虚偽の内容')$$,
  'e01 を非表示にする');
select throws_ok($$select public.admin_hide_event(current_setting('t.r_event')::uuid, 'false_information')$$,
  'P0001', 'invalid_status', '二重に非表示にできない');
reset role;

select results_eq(
  $$select status, hidden_at is not null, cancelled_at is not null from public.events
    where id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  $$values ('cancelled'::text, true, true)$$,
  '開催前の募集は、非表示と同時に中止'
);
select results_eq(
  $$select user_id, type, count(*) from public.notifications
    where event_id = 'eeeeeeee-0000-4000-8000-000000000001' group by user_id, type order by user_id$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'event_hidden'::text, 1::bigint),
    ('aaaaaaaa-0000-4000-8000-000000000002'::uuid, 'event_hidden', 1),
    ('aaaaaaaa-0000-4000-8000-000000000003'::uuid, 'event_hidden', 1)$$,
  '主催者・承認済み・承認待ちに非表示が1件ずつ。中止の通知は重ねない'
);
select results_eq(
  $$select count(*), min(target_user_id::text) from private.moderation_actions where action = 'hide_event'$$,
  $$values (1::bigint, 'aaaaaaaa-0000-4000-8000-000000000001'::text)$$,
  '非表示の措置を1件記録する（対象は主催者）'
);
select throws_ok($$update public.events set hidden_at = null where id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  'P0001', 'invalid_status_change', '非表示は戻せない');

select pg_temp.as_user(4);
set local role authenticated;
select throws_ok($$select public.submit_report('event', 'eeeeeeee-0000-4000-8000-000000000001', 'other')$$,
  'P0001', 'report_target_not_found', '非表示の募集は通報できない');
reset role;

-- 終了した募集の非表示：中止にせず、主催者だけに通知する（DB-24）
insert into private.reports (reporter_id, subject_user_id, event_id, reason, status, snapshot, snapshot_version)
values (pg_temp.uid(2), pg_temp.uid(1), 'eeeeeeee-0000-4000-8000-000000000002', 'other', 'open', '{}', 1);
select pg_temp.keep_report('r_ended', 2, 'eeeeeeee-0000-4000-8000-000000000002');
select pg_temp.app('eeeeeeee-0000-4000-8000-000000000002', 3, 'approved');
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select lives_ok($$select public.admin_hide_event(current_setting('t.r_ended')::uuid, 'other')$$,
  '終了した e02 を非表示にする');
reset role;
select is((select status from public.events where id = 'eeeeeeee-0000-4000-8000-000000000002'), 'open',
  '終了した募集は中止にしない');
select results_eq(
  $$select user_id from public.notifications where event_id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid)$$,
  '終了した募集の非表示は、主催者だけに届く'
);


-- ---------------------------------------------------------------------
-- 管理者の権限の付け方（06の4-1、11の4-1）
-- ---------------------------------------------------------------------
select pg_temp.as_user(4);
set local role authenticated;
select throws_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000004'$$,
  '42501', null, '自分で自分を管理者にできない');
select results_eq($$select role from public.users$$, $$values ('user'::text)$$, '役割は変わらない');
reset role;
select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000004'$$,
  '42501', null, '管理者も、ほかの人を管理者にできない');
reset role;

select throws_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000010'$$,
  'P0001', 'admin_not_allowed', '多要素認証がないアカウントは管理者にできない');
select pg_temp.mfa(10, 'unverified');
select throws_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000010'$$,
  'P0001', 'admin_not_allowed', '確認していない多要素認証では管理者にできない');
select pg_temp.mfa(4, 'verified');
select throws_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000004'$$,
  'P0001', 'admin_not_allowed', '一般の利用（プロフィール・通報など）があるアカウントは管理者にできない');
select pg_temp.mfa(5, 'verified');
select throws_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000005'$$,
  'P0001', 'admin_not_allowed', '通報したことがあるアカウントも管理者にできない');
select throws_ok($$insert into public.users (id, role) values (gen_random_uuid(), 'admin')$$,
  'P0001', 'admin_not_allowed', '管理者の行を直接作れない');
select pg_temp.mfa(10, 'verified');
select lives_ok($$update public.users set role = 'admin' where id = 'aaaaaaaa-0000-4000-8000-000000000010'$$,
  '確認済みの多要素認証があり、利用の跡のないアカウントは、運営者が管理者にできる');
select lives_ok($$update public.users set role = 'user' where id = 'aaaaaaaa-0000-4000-8000-000000000010'$$,
  '運営者は管理者の権限を外せる');
select pg_temp.as_user(10, 'aal2');
set local role authenticated;
select throws_ok($$select public.admin_list_reports()$$, 'P0001', 'not_allowed', '外した後は管理の関数を使えない');
reset role;


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩くすると、上の「読めない」「使えない」の試験が失敗する状態になる
-- ---------------------------------------------------------------------
grant select on private.reports to authenticated;
create policy zz_loose_reports on private.reports for select to authenticated using (true);
select pg_temp.as_user(5);
set local role authenticated;
select isnt_empty($$select 1 from private.reports where reporter_id <> 'aaaaaaaa-0000-4000-8000-000000000005'$$,
  '緩い権限とポリシーがあると、他人の通報が読める（試験が誤りを見つけられる）');
reset role;

create or replace function private.require_admin()
  returns uuid
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select u.id from public.users as u where u.id = auth.uid() and u.role = 'admin';
$$;
select pg_temp.as_user(6, 'aal1');
set local role authenticated;
select lives_ok($$select public.admin_list_reports()$$,
  'aal2 の確かめを外すと、aal1 の管理者が使える（試験が誤りを見つけられる）');
reset role;

select * from finish();

rollback;
