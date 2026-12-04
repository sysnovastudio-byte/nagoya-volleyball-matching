-- 通知の RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 7。docs/06 の4-11・5-13・6-4・8-5、docs/12 の SCR-012）
-- 必ず試すこと：
--   自分の通知しか読めない・既読にできない・消せない／各処理で正しい相手に正しい種類が1件だけ届く／
--   処理が失敗したら通知もできない／消した通知が同じ出来事で作り直されない／非表示の募集は開催日時だけ／
--   取り消しの理由を返さない／90日を過ぎた通知を返さない／
--   試験が誤りを見つけられる（わざと緩いポリシーを加えると、他人の通知が見える）
-- 同時の操作は supabase/tests/concurrency/notifications.mjs で行う（1つのトランザクションでは試せないため）
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- 01 H：主催者、02 P：参加者、03 Q：却下される人、04 X：承認を取り消される人、05 R：取り下げる人、
-- 06 W：退会の手続き中になる人、07 N：プロフィールなし
-- e01：申請の各処理、e02：中止、e03：終了した募集（非表示は主催者だけ）、e04：非表示（開催前）、e05：終了済み（申請の失敗）
-- ---------------------------------------------------------------------
create function pg_temp.signup(p_id uuid)
  returns void
  language plpgsql
as $$
begin
  insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
  values (
    '00000000-0000-0000-0000-000000000000', p_id, 'authenticated', 'authenticated',
    p_id::text || '@example.test',
    jsonb_build_object(
      'birthdate', '1990-01-01',
      'agreements', jsonb_build_object('terms', '2026-12-01', 'privacy', '2026-12-01', 'message_review', '2026-12-01')
    )
  );
end;
$$;

create function pg_temp.event(p_id uuid, p_starts_at timestamptz)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id
  )
  values (
    p_id, 'aaaaaaaa-0000-4000-8000-000000000001', 'バレー ' || left(p_id::text, 8), p_starts_at,
    p_starts_at + interval '2 hours', 'nagoya', 'naka', array['beginner'], 10, 500, gen_random_uuid()
  );
end;
$$;

-- 利用者を切り替える（n は ID の末尾の番号）。続けて set local role authenticated を打つ
create function pg_temp.as_user(p_n integer)
  returns void
  language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object(
    'sub', 'aaaaaaaa-0000-4000-8000-0000000000' || lpad(p_n::text, 2, '0'), 'role', 'authenticated', 'aal', 'aal1'
  )::text, true);
end;
$$;

-- 受け取った人ごとの、種類と件数（postgres で数える）
create function pg_temp.notes(p_n integer)
  returns table (type text, n bigint)
  language sql
as $$
  select n.type, count(*)
  from public.notifications as n
  where n.user_id = ('aaaaaaaa-0000-4000-8000-0000000000' || lpad(p_n::text, 2, '0'))::uuid
  group by n.type
  order by n.type;
$$;

-- 申請の ID（募集と人から求める）
create function pg_temp.app_id(p_event uuid, p_n integer)
  returns uuid
  language sql
as $$
  select ep.id from public.event_participants as ep
  where ep.event_id = p_event
    and ep.user_id = ('aaaaaaaa-0000-4000-8000-0000000000' || lpad(p_n::text, 2, '0'))::uuid
  order by ep.attempt_no desc
  limit 1;
$$;

-- 申請の ID を postgres で求めて置く。利用者に切り替えた後は current_setting('t.app')::uuid で読む
-- （一時的な関数を利用者の権限で呼ばないため）
create function pg_temp.keep_app(p_event uuid, p_n integer)
  returns void
  language sql
as $$
  select set_config('t.app', pg_temp.app_id(p_event, p_n)::text, true);
$$;

do $$
declare
  i integer;
begin
  for i in 1..7 loop
    perform pg_temp.signup(('aaaaaaaa-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid);
  end loop;
end
$$;

insert into public.profiles (user_id, nickname, experience_level)
select u.id, 'ひと' || right(u.id::text, 2), 'beginner'
from public.users as u
where u.id <> 'aaaaaaaa-0000-4000-8000-000000000007';

select pg_temp.event('eeeeeeee-0000-4000-8000-000000000001', now() + interval '2 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000002', now() + interval '2 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000003', now() - interval '1 day');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000004', now() + interval '2 days');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000005', now() - interval '1 day');


-- ---------------------------------------------------------------------
-- 権限（06の6-1）
-- ---------------------------------------------------------------------
select ok(
  not has_table_privilege('anon', 'public.notifications', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.notifications', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  '未ログイン・service_role には、notifications の権限がない'
);
select ok(
  has_column_privilege('authenticated', 'public.notifications', 'type', 'SELECT')
  and not has_column_privilege('authenticated', 'public.notifications', 'dedupe_key', 'SELECT')
  and not has_table_privilege('authenticated', 'public.notifications', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'ログイン済みは notifications を SELECT だけ（dedupe_key を除く）'
);
select ok(
  not has_function_privilege('authenticated', 'private.create_notification(uuid, text, uuid, uuid, text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.notify_application(uuid, text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.notify_event(uuid, text, bigint)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.get_my_notifications(integer, integer)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.count_unread_notifications()', 'EXECUTE'),
  '通知を作る関数は外から実行できず、未ログインは通知の関数を実行できない'
);
select is_empty(
  $$select a.name from pg_proc as p
    cross join lateral unnest(p.proargnames) as a (name)
    where p.oid = 'public.get_my_notifications(integer, integer)'::regprocedure
      and (a.name like '%reason%' or a.name like '%dedupe%' or a.name like '%address%')$$,
  'get_my_notifications は取り消しの理由・重複防止の鍵・住所を返さない'
);


-- ---------------------------------------------------------------------
-- 未ログイン（anon）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"role": "anon"}';
set local role anon;
select throws_ok($$select * from public.notifications$$, '42501', null, '未ログインは通知を読めない');
select throws_ok($$select * from public.get_my_notifications()$$, '42501', null, '未ログインは通知の一覧を読めない');
reset role;


-- ---------------------------------------------------------------------
-- 申請の各処理：正しい相手に正しい種類が1件だけ届く
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$, 'P が申請する');
reset role;
select results_eq($$select * from pg_temp.notes(1)$$, $$values ('application_received'::text, 1::bigint)$$,
  '申請：主催者に参加申請が1件');
select is_empty($$select * from pg_temp.notes(2)$$, '申請：申請した P には届かない');
select is((select participant_id from public.notifications where user_id = 'aaaaaaaa-0000-4000-8000-000000000001'),
  pg_temp.app_id('eeeeeeee-0000-4000-8000-000000000001', 2), '参加申請の通知は、その申請を指す');

select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 2);
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.approve_application(current_setting('t.app')::uuid)$$,
  'H が P を承認する');
reset role;
select results_eq($$select * from pg_temp.notes(2)$$, $$values ('application_approved'::text, 1::bigint)$$,
  '承認：申請者に承認が1件');
select results_eq($$select * from pg_temp.notes(1)$$, $$values ('application_received'::text, 1::bigint)$$,
  '承認：主催者には増えない');

select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 2);
select pg_temp.as_user(2);
set local role authenticated;
select lives_ok($$select public.cancel_participation(current_setting('t.app')::uuid)$$,
  'P がキャンセルする');
reset role;
select results_eq($$select * from pg_temp.notes(1)$$,
  $$values ('application_received'::text, 1::bigint), ('participation_cancelled', 1)$$,
  'キャンセル：主催者にキャンセルが1件');

select pg_temp.as_user(3);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$, 'Q が申請する');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 3);
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.reject_application(current_setting('t.app')::uuid)$$,
  'H が Q を却下する');
reset role;
select results_eq($$select * from pg_temp.notes(3)$$, $$values ('application_rejected'::text, 1::bigint)$$,
  '却下：申請者に却下が1件');

select pg_temp.as_user(4);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$, 'X が申請する');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 4);
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.approve_application(current_setting('t.app')::uuid)$$,
  'H が X を承認する');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 4);
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.revoke_approval(current_setting('t.app')::uuid, 'safety')$$,
  'H が X の承認を取り消す');
reset role;
select results_eq($$select * from pg_temp.notes(4)$$,
  $$values ('application_approved'::text, 1::bigint), ('approval_revoked', 1)$$,
  '承認の取り消し：参加者に取り消しが1件');

select pg_temp.as_user(5);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$, 'R が申請する');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 5);
select pg_temp.as_user(5);
set local role authenticated;
select lives_ok($$select public.retract_application(current_setting('t.app')::uuid)$$,
  'R が取り下げる');
reset role;
select is((select count(*)::int from public.notifications
  where participant_id = pg_temp.app_id('eeeeeeee-0000-4000-8000-000000000001', 5)), 1,
  '取り下げ：参加申請の1件だけで、取り下げは通知しない（Q-15）');

select is((select count(*)::int from public.notifications), 9, 'ここまでの通知は合わせて9件');


-- ---------------------------------------------------------------------
-- 処理が失敗したら通知もできない
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000005')$$, 'P0001', null,
  '終了した募集には申請できない');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 3);
select pg_temp.as_user(1);
set local role authenticated;
select throws_ok($$select public.approve_application(current_setting('t.app')::uuid)$$,
  'P0001', null, '却下した申請は承認できない');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000001', 2);
select pg_temp.as_user(1);
set local role authenticated;
select throws_ok($$select public.revoke_approval(current_setting('t.app')::uuid, 'x')$$,
  'P0001', null, 'キャンセルした参加は取り消せない');
reset role;
select is((select count(*)::int from public.notifications), 9, '失敗した処理では、通知は増えない');

-- 処理の途中（通知を作った後）で失敗しても、通知は残らない
create function pg_temp.fail_after_notify()
  returns trigger
  language plpgsql
as $$
begin
  raise exception using errcode = 'P0001', message = 'forced_failure';
end;
$$;
create trigger zz_fail_after_notify after insert on public.notifications
  for each row execute function pg_temp.fail_after_notify();
select pg_temp.as_user(6);
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$, 'P0001', 'forced_failure',
  '通知の後で失敗させる');
reset role;
drop trigger zz_fail_after_notify on public.notifications;
select is((select count(*)::int from public.notifications), 9, '途中で失敗した処理では、通知も申請も残らない');
select is(pg_temp.app_id('eeeeeeee-0000-4000-8000-000000000001', 6), null::uuid, '申請も残らない');


-- ---------------------------------------------------------------------
-- 募集の中止：承認待ち・承認済みの人に1件ずつ。主催者・退会の手続き中の人には届かない
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$, 'P が e02 に申請する');
reset role;
select pg_temp.as_user(3);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$, 'Q が e02 に申請する');
reset role;
select pg_temp.as_user(6);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$, 'W が e02 に申請する');
reset role;
select pg_temp.as_user(5);
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$, 'R が e02 に申請する');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000002', 5);
select pg_temp.as_user(5);
set local role authenticated;
select lives_ok($$select public.retract_application(current_setting('t.app')::uuid)$$,
  'R が取り下げる');
reset role;
select pg_temp.keep_app('eeeeeeee-0000-4000-8000-000000000002', 2);
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.approve_application(current_setting('t.app')::uuid)$$,
  'H が P を承認する');
reset role;
update public.users set status = 'withdrawing', withdrawal_requested_at = now()
where id = 'aaaaaaaa-0000-4000-8000-000000000006';

select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.cancel_event('eeeeeeee-0000-4000-8000-000000000002')$$, 'H が e02 を中止する');
reset role;
select set_eq(
  $$select user_id from public.notifications where event_id = 'eeeeeeee-0000-4000-8000-000000000002' and type = 'event_cancelled'$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000002'::uuid), ('aaaaaaaa-0000-4000-8000-000000000003'::uuid)$$,
  '中止：承認済みの P と承認待ちの Q だけに届く（取り下げた R・退会の手続き中の W・主催者には届かない）'
);
select is((select count(*)::int from public.notifications where event_id = 'eeeeeeee-0000-4000-8000-000000000002'
  and type = 'event_cancelled'), 2, '中止の通知は1人1件');
select is((select count(*)::int from public.notifications
  where user_id = 'aaaaaaaa-0000-4000-8000-000000000006'), 0, '退会の手続き中の W には、申請の承認なども含めて届いていない');

select lives_ok($$select private.notify_event('eeeeeeee-0000-4000-8000-000000000002', 'cancelled', null)$$,
  '同じ中止の通知をもう一度作ろうとする');
select is((select count(*)::int from public.notifications where event_id = 'eeeeeeee-0000-4000-8000-000000000002'
  and type = 'event_cancelled'), 2, '同じ出来事では作り直さない');


-- ---------------------------------------------------------------------
-- 非表示（PR 8 の管理者の非表示が呼ぶ部品）：開催前は承認待ち・承認済みの人と主催者、終了した募集は主催者だけ
-- ---------------------------------------------------------------------
insert into public.event_participants (event_id, host_id, user_id, attempt_no, status)
values ('eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000001',
  'aaaaaaaa-0000-4000-8000-000000000002', 1, 'pending'),
  ('eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001',
  'aaaaaaaa-0000-4000-8000-000000000003', 1, 'pending');
update public.event_participants set status = 'approved', decided_at = now()
where event_id = 'eeeeeeee-0000-4000-8000-000000000003';

select lives_ok($$select private.notify_event('eeeeeeee-0000-4000-8000-000000000004', 'hidden',
  1)$$, '開催前の e04 の非表示を通知する');
select set_eq(
  $$select user_id from public.notifications where event_id = 'eeeeeeee-0000-4000-8000-000000000004' and type = 'event_hidden'$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid), ('aaaaaaaa-0000-4000-8000-000000000002'::uuid)$$,
  '開催前の非表示：主催者と承認待ちの P に届く'
);
select lives_ok($$select private.notify_event('eeeeeeee-0000-4000-8000-000000000003', 'hidden',
  2)$$, '終了した e03 の非表示を通知する');
select set_eq(
  $$select user_id from public.notifications where event_id = 'eeeeeeee-0000-4000-8000-000000000003'$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid)$$,
  '終了した募集の非表示：主催者だけに届く（DB-24）'
);
select throws_ok($$select private.notify_event('eeeeeeee-0000-4000-8000-000000000004', 'hidden', null)$$,
  'P0001', 'invalid_argument', '非表示の通知は措置の ID が要る');

update public.events set hidden_at = now(), status = 'cancelled', cancelled_at = now()
where id = 'eeeeeeee-0000-4000-8000-000000000004';


-- ---------------------------------------------------------------------
-- 読む：自分の通知だけ。非表示の募集は開催日時だけ。申請者は主催者に公開項目だけ
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select is((select count(*)::int from public.notifications), 4, 'P は表から自分の通知だけ読める（承認2・中止・非表示）');
select is((select count(*)::int from public.get_my_notifications()), 4, 'P の一覧は自分の通知だけ');
select results_eq(
  $$select event_id, title, starts_at is not null, participant_id from public.get_my_notifications()
    where type = 'event_hidden'$$,
  $$values (null::uuid, null::text, true, null::uuid)$$,
  '非表示の募集は開催日時だけ（ID・タイトルを返さない）'
);
select is_empty($$select 1 from public.get_my_notifications()
    where type = 'application_approved' and (applicant_user_id is not null or applicant_nickname is not null)$$,
  '自分あての承認には申請者の情報を付けない');
reset role;

select pg_temp.as_user(1);
set local role authenticated;
select results_eq(
  $$select applicant_user_id, applicant_nickname, applicant_age_group is not null from public.get_my_notifications()
    where type = 'participation_cancelled'$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000002'::uuid, 'ひと02'::text, true)$$,
  '主催者には、キャンセルした申請者のニックネームと年代を返す'
);
reset role;

select pg_temp.as_user(7);
set local role authenticated;
select is_empty($$select 1 from public.notifications$$, '未登録の N は他人の通知を読めない');
select is_empty($$select * from public.get_my_notifications()$$, '未登録の N の一覧は空');
select is(public.count_unread_notifications(), 0, '未登録の N の未読は0');
reset role;

-- 停止中は読めない
update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000002';
select pg_temp.as_user(2);
set local role authenticated;
select is_empty($$select 1 from public.notifications$$, '停止中は表から通知を読めない');
select throws_ok($$select * from public.get_my_notifications()$$, 'P0001', 'not_allowed', '停止中は一覧を読めない');
reset role;
update public.users set status = 'active' where id = 'aaaaaaaa-0000-4000-8000-000000000002';


-- ---------------------------------------------------------------------
-- 既読・未読の数：自分の通知だけ
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select is(public.count_unread_notifications(), 4, 'P の未読は4件');
select lives_ok($$select public.mark_notifications_read()$$, 'P がすべて既読にする');
select is(public.count_unread_notifications(), 0, 'P の未読は0件');
select ok((select bool_and(is_read) from public.get_my_notifications()), 'P の通知はすべて既読');
select throws_ok($$update public.notifications set read_at = null$$, '42501', null, '表を直接書き換えられない');
reset role;
select is((select count(*)::int from public.notifications
  where user_id <> 'aaaaaaaa-0000-4000-8000-000000000002' and read_at is not null), 0,
  'P の既読は、他人の通知を既読にしない');


-- ---------------------------------------------------------------------
-- 削除：自分の通知だけ。一覧・未読の数に出ず、同じ出来事で作り直されない
-- ---------------------------------------------------------------------
select pg_temp.as_user(3);
set local role authenticated;
select is(public.count_unread_notifications(), 2, 'Q の未読は2件（却下・中止）');
select lives_ok(
  format('select public.delete_notification(%L)', (select id from public.get_my_notifications() where type = 'application_rejected')),
  'Q が却下の通知を消す'
);
select is(public.count_unread_notifications(), 1, '消した通知は未読の数に出ない');
select is_empty($$select 1 from public.get_my_notifications() where type = 'application_rejected'$$,
  '消した通知は一覧に出ない');
select is_empty($$select 1 from public.notifications where type = 'application_rejected'$$,
  '消した通知は表からも読めない');
select throws_ok($$select public.delete_notification(gen_random_uuid())$$,
  'P0001', 'notification_not_found', 'ない通知は消せない');
reset role;

-- 他人（主催者）の通知の ID を postgres で求めて置き、Q から消そうとする
select set_config('t.note', (select id::text from public.notifications
  where user_id = 'aaaaaaaa-0000-4000-8000-000000000001' order by created_at limit 1), true);
select pg_temp.as_user(3);
set local role authenticated;
select throws_ok($$select public.delete_notification(current_setting('t.note')::uuid)$$,
  'P0001', 'notification_not_found', '他人の通知は消せない（他人の通知があるかを知らせない）');
reset role;
select is((select count(*)::int from public.notifications
  where user_id = 'aaaaaaaa-0000-4000-8000-000000000001' and deleted_at is not null), 0, '主催者の通知は消えていない');

select lives_ok(
  $$select private.notify_application(pg_temp.app_id('eeeeeeee-0000-4000-8000-000000000001', 3), 'rejected')$$,
  '同じ却下の通知をもう一度作ろうとする'
);
select is((select count(*)::int from public.notifications
  where user_id = 'aaaaaaaa-0000-4000-8000-000000000003' and type = 'application_rejected' and deleted_at is not null), 1,
  '消した通知は同じ出来事で作り直されない（1件のまま、消したまま）');


-- ---------------------------------------------------------------------
-- 90日を過ぎた通知は返さず、数えない
-- ---------------------------------------------------------------------
update public.notifications set created_at = now() - interval '91 days', read_at = null
where user_id = 'aaaaaaaa-0000-4000-8000-000000000004' and type = 'approval_revoked';
select pg_temp.as_user(4);
set local role authenticated;
select is_empty($$select 1 from public.get_my_notifications() where type = 'approval_revoked'$$,
  '90日を過ぎた通知は一覧に出ない');
select is(public.count_unread_notifications(), 1, '90日を過ぎた未読は数えない（承認の1件だけ）');
reset role;


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩いポリシーを加えると、N が他人の通知を読めてしまう（上の「読めない」の試験が失敗する状態）
-- ---------------------------------------------------------------------
create policy zz_loose_notifications on public.notifications for select to authenticated using (true);

select pg_temp.as_user(7);
set local role authenticated;
select isnt_empty($$select 1 from public.notifications$$,
  '緩いポリシーがあると、他人の通知が読める（試験が誤りを見つけられる）');
reset role;

select * from finish();

rollback;
