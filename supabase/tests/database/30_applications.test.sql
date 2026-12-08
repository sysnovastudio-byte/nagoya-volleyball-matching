-- 申請（event_participants）の RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 4。docs/06 の5-1・5-2・5-4・8-2・14-2・14-8）
-- 必ず試すこと：
--   他人の申請を見られない・操作できない／主催者以外は承認・却下できない／重複して申請できない／
--   承認された人だけが住所を読める／取り消し・キャンセル後は住所を読めない／再申請は合計3回まで／
--   満員でも申請でき、満員の承認は定員＋1（100まで）／開催開始後は承認・却下できない／
--   主催者は自分の募集に申請できない／申請の回数（1日20件）／一覧から隠しても主催者の一覧と回数は変わらない／
--   試験が誤りを見つけられる（わざと緩いポリシーを加えると、他人の申請が見える）
-- 同時の操作は supabase/tests/concurrency/ で行う（1つのトランザクションでは試せないため）
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- H：主催者、P1・P2・P3：申請者、X：ほかの利用者（主催者でない）、S：停止中、N：プロフィールなし、
-- R：回数の試験、B001〜B100：定員100の募集の承認済みの人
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

create function pg_temp.event(p_id uuid, p_host uuid, p_starts_at timestamptz, p_capacity integer default 2)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id
  )
  values (
    p_id, p_host, 'バレー ' || left(p_id::text, 8), p_starts_at, p_starts_at + interval '2 hours',
    'nagoya', 'naka', array['beginner'], p_capacity, 500, gen_random_uuid()
  );
  insert into public.event_locations (event_id, venue_name, address)
  values (p_id, '体育館', '名古屋市中区 1-2-3 ' || left(p_id::text, 8));
end;
$$;

-- 申請の行を作る（pending で作り、状態を変える。トリガーが pending 以外の追加を断るため）
create function pg_temp.app(
  p_id uuid, p_event uuid, p_user uuid, p_status text, p_attempt smallint default 1,
  p_applied_at timestamptz default now()
)
  returns void
  language plpgsql
as $$
begin
  insert into public.event_participants (id, event_id, host_id, user_id, attempt_no, status, applied_at)
  select p_id, e.id, e.host_id, p_user, p_attempt, 'pending', p_applied_at
  from public.events as e where e.id = p_event;
  if p_status in ('approved', 'rejected', 'cancelled', 'revoked') then
    update public.event_participants set status = case when p_status = 'rejected' then 'rejected' else 'approved' end,
      decided_at = now() where id = p_id;
  end if;
  if p_status = 'cancelled' then
    update public.event_participants set status = 'cancelled', cancelled_at = now() where id = p_id;
  elsif p_status = 'revoked' then
    update public.event_participants set status = 'revoked', revoked_at = now(), revoke_reason = 'other' where id = p_id;
  elsif p_status = 'retracted' then
    update public.event_participants set status = 'retracted', retracted_at = now() where id = p_id;
  end if;
end;
$$;

do $$
declare
  i integer;
begin
  for i in 1..8 loop
    perform pg_temp.signup(('aaaaaaaa-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid);
  end loop;
  for i in 1..100 loop
    perform pg_temp.signup(('bbbbbbbb-0000-4000-8000-000000000' || lpad(i::text, 3, '0'))::uuid);
  end loop;
end
$$;

insert into public.profiles (user_id, nickname, experience_level, gender)
select u.id, 'ひと' || right(u.id::text, 3), 'beginner', 'female'
from public.users as u
where u.id <> 'aaaaaaaa-0000-4000-8000-000000000007';

-- e01：受付中（定員2）、e02：定員1（P1 が承認済みで満員）、e03：開催中、e04：中止、e05：非表示、
-- e06：終了、e07：定員100（100人が承認済み）、e08：再申請の試験、e09：定員1（停止中の S が申請中）、
-- e11：取り消し・キャンセルと住所の試験、e12：S（停止中）の募集。d01〜d22：X の募集（回数の試験）
do $$
declare
  i integer;
begin
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '2 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '3 days', 1);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '1 hour');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '4 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000005', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '5 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000006', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '3 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000007', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '6 days', 100);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000008', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '7 days', 10);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000009', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '8 days', 1);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000011', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '9 days', 10);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000012', 'aaaaaaaa-0000-4000-8000-000000000006', now() + interval '3 days');
  for i in 1..22 loop
    perform pg_temp.event(('dddddddd-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid,
      'aaaaaaaa-0000-4000-8000-000000000005', now() + interval '5 days');
  end loop;
end
$$;

do $$
declare
  i integer;
begin
  perform pg_temp.app('abababab-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000002', 'eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000003', 'pending');
  perform pg_temp.app('abababab-0000-4000-8000-000000000003', 'eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000004', 'pending');
  perform pg_temp.app('abababab-0000-4000-8000-000000000004', 'eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000002', 'pending');
  perform pg_temp.app('abababab-0000-4000-8000-000000000005', 'eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000003', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000006', 'eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000007', 'eeeeeeee-0000-4000-8000-000000000005', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000008', 'eeeeeeee-0000-4000-8000-000000000006', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000009', 'eeeeeeee-0000-4000-8000-000000000007', 'aaaaaaaa-0000-4000-8000-000000000002', 'pending');
  perform pg_temp.app('abababab-0000-4000-8000-000000000010', 'eeeeeeee-0000-4000-8000-000000000011', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000011', 'eeeeeeee-0000-4000-8000-000000000011', 'aaaaaaaa-0000-4000-8000-000000000003', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000012', 'eeeeeeee-0000-4000-8000-000000000011', 'aaaaaaaa-0000-4000-8000-000000000004', 'pending');
  perform pg_temp.app('abababab-0000-4000-8000-000000000014', 'eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000006', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000015', 'eeeeeeee-0000-4000-8000-000000000009', 'aaaaaaaa-0000-4000-8000-000000000006', 'pending');
  for i in 1..100 loop
    perform pg_temp.app(gen_random_uuid(), 'eeeeeeee-0000-4000-8000-000000000007',
      ('bbbbbbbb-0000-4000-8000-000000000' || lpad(i::text, 3, '0'))::uuid, 'approved');
  end loop;
  -- R：直近24時間に19件（取り下げ・キャンセルを含む）と、25時間前に1件
  for i in 1..19 loop
    perform pg_temp.app(gen_random_uuid(), ('dddddddd-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid,
      'aaaaaaaa-0000-4000-8000-000000000008', case when i <= 5 then 'retracted' when i <= 8 then 'cancelled' else 'pending' end);
  end loop;
  perform pg_temp.app(gen_random_uuid(), 'dddddddd-0000-4000-8000-000000000020',
    'aaaaaaaa-0000-4000-8000-000000000008', 'pending', 1::smallint, now() - interval '25 hours');
end
$$;

update public.events set status = 'cancelled', cancelled_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000004';
update public.events set hidden_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000005';
update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000006';


-- ---------------------------------------------------------------------
-- 権限（06の6-1）
-- ---------------------------------------------------------------------
select ok(
  not has_table_privilege('anon', 'public.event_participants', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.event_participants', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  '未ログイン・service_role には、event_participants の権限がない'
);
select ok(
  has_column_privilege('authenticated', 'public.event_participants', 'status', 'SELECT')
  and not has_column_privilege('authenticated', 'public.event_participants', 'revoke_reason', 'SELECT')
  and not has_column_privilege('authenticated', 'public.event_participants', 'hidden_by_user_at', 'SELECT')
  and not has_table_privilege('authenticated', 'public.event_participants', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'ログイン済みは event_participants を SELECT だけ（取り消しの理由・一覧から削除した日時を除く）'
);
select is_empty(
  $$select a.name from pg_proc as p
    cross join lateral unnest(p.proargnames) as a (name)
    where p.oid in ('public.list_event_applicants(uuid, integer, integer)'::regprocedure,
                    'public.get_my_participations(integer, integer)'::regprocedure)
      and a.name in ('revoke_reason', 'hidden_by_user_at', 'birthdate', 'address')$$,
  'list_event_applicants・get_my_participations は、取り消しの理由・生年月日・住所を返さない'
);
select ok(
  not has_function_privilege('authenticated', 'private.assert_counterpart_available(uuid, uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.notify_application(uuid, text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.lock_application_as_host(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.lock_application_as_applicant(uuid)', 'EXECUTE'),
  '相手の判定・通知・ロックの部品は、外から実行できない'
);


-- ---------------------------------------------------------------------
-- 未ログイン（anon）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"role": "anon"}';
set local role anon;
select throws_ok($$select * from public.event_participants$$, '42501', null, '未ログインは申請を読めない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$, '42501', null,
  '未ログインは申請できない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000002')$$, '42501', null,
  '未ログインは承認できない');
reset role;


-- ---------------------------------------------------------------------
-- 見える範囲（RLS）：他人の申請を見られない
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.event_participants where host_id <> 'aaaaaaaa-0000-4000-8000-000000000005'$$,
  'X は、自分が主催していない募集の他人の申請を1件も読めない');
select throws_ok($$select public.list_event_applicants('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'event_not_found', '主催者でない人は、応募者の一覧を読めない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select set_eq($$select id from public.event_participants$$,
  $$values ('abababab-0000-4000-8000-000000000002'::uuid), ('abababab-0000-4000-8000-000000000005'),
           ('abababab-0000-4000-8000-000000000011')$$,
  'P2 は自分の申請だけを読める（同じ募集のほかの人の申請は読めない）');
select throws_ok($$select revoke_reason from public.event_participants$$, '42501', null,
  '取り消しの理由の列は読めない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is(
  (select count(*) from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000002'),
  3::bigint, '主催者は自分の募集の申請を読める'
);
select is_empty($$select 1 from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000005'$$,
  '主催者も、非表示の募集の申請は読めない（DB-19）');
select throws_ok($$select public.list_event_applicants('eeeeeeee-0000-4000-8000-000000000005')$$,
  'P0001', 'event_not_found', '非表示の募集の応募者一覧は、主催者にも返さない');
select throws_ok($$update public.event_participants set status = 'approved' where id = 'abababab-0000-4000-8000-000000000002'$$,
  '42501', null, '主催者も表を直接書き換えられない');
select throws_ok($$insert into public.event_participants (event_id, host_id, user_id, attempt_no, status)
    values ('eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', 1, 'pending')$$,
  '42501', null, '表に直接追加できない');
select results_eq(
  $$select nickname, age_group, status, capacity, approved_count, can_approve, can_reject
    from public.list_event_applicants('eeeeeeee-0000-4000-8000-000000000002') order by applied_at, participant_id$$,
  $$values ('ひと002'::text, '30s'::text, 'approved'::text, 1, 1::bigint, false, false),
           ('ひと003', '30s', 'pending', 1, 1::bigint, true, true),
           ('ひと004', '30s', 'pending', 1, 1::bigint, true, true)$$,
  '応募者一覧：公開項目・年代（生年月日から計算）・状態・定員・承認済み人数・承認と却下ができるか'
);
select results_eq(
  $$select can_approve, can_reject from public.list_event_applicants('eeeeeeee-0000-4000-8000-000000000003')
    where participant_id = 'abababab-0000-4000-8000-000000000004'$$,
  $$values (false, false)$$,
  '開催中の募集では、承認・却下できない'
);
reset role;


-- ---------------------------------------------------------------------
-- 住所（06の5-4）：承認された人だけが、終了・中止まで読める
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select set_eq($$select event_id from public.event_locations$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000002'::uuid), ('eeeeeeee-0000-4000-8000-000000000011')$$,
  'P1 は承認された開催前の募集の住所だけを読める（申請中・開催中の申請中・中止・非表示・終了は読めない）');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select set_eq($$select event_id from public.event_locations$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000003'::uuid), ('eeeeeeee-0000-4000-8000-000000000011')$$,
  'P2 は承認された募集の住所を、開催中も読める（申請中の e02 は読めない）');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000006", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  '承認済みでも、停止中の人は住所を読めない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.event_locations where event_id::text like 'eeeeeeee%'$$,
  '申請していない人は住所を読めない');
reset role;


-- ---------------------------------------------------------------------
-- 申請（apply_to_event）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'own_event', '主催者は自分の募集に申請できない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000007", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'profile_required', 'プロフィールのない人は申請できない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000006", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$,
  'P0001', 'not_allowed', '停止中の人は申請できない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000003')$$,
  'P0001', 'event_closed', '開催中の募集には申請できない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000004')$$,
  'P0001', 'event_closed', '中止した募集には申請できない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000006')$$,
  'P0001', 'event_closed', '終了した募集には申請できない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000005')$$,
  'P0001', 'event_not_found', '非表示の募集には申請できない（ない募集と同じ）');
select throws_ok($$select public.apply_to_event('99999999-0000-4000-8000-000000000000')$$,
  'P0001', 'event_not_found', 'ない募集には申請できない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000012')$$,
  'P0001', 'counterpart_unavailable', '主催者が停止中の募集には申請できない（相手の事情のコード）');
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$,
  '満員の募集にも申請できる（承認待ち）');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'already_applied', '同じ募集に重複して申請できない');
select results_eq(
  $$select status, attempt_no from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  $$values ('pending'::text, 1::smallint)$$,
  '申請は pending・1回目で作られる'
);
reset role;


-- ---------------------------------------------------------------------
-- 他人の申請を操作できない／主催者以外は承認・却下できない
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'application_not_found', '主催者でない人は承認できない');
select throws_ok($$select public.reject_application('abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'application_not_found', '主催者でない人は却下できない');
select throws_ok($$select public.revoke_approval('abababab-0000-4000-8000-000000000010', 'other')$$,
  'P0001', 'application_not_found', '主催者でない人は承認を取り消せない');
select throws_ok($$select public.cancel_participation('abababab-0000-4000-8000-000000000001')$$,
  'P0001', 'application_not_found', '他人の参加をキャンセルできない');
select throws_ok($$select public.retract_application('abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'application_not_found', '他人の申請を取り下げられない');
select throws_ok($$select public.hide_my_participation('abababab-0000-4000-8000-000000000006')$$,
  'P0001', 'application_not_found', '他人の行を一覧から削除できない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'application_not_found', '申請者は自分の申請を承認できない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000003')$$,
  'P0001', 'application_not_found', '申請者は同じ募集のほかの人の申請を承認できない');
reset role;

select results_eq(
  $$select status from public.event_participants
    where id in ('abababab-0000-4000-8000-000000000001', 'abababab-0000-4000-8000-000000000002',
                 'abababab-0000-4000-8000-000000000003', 'abababab-0000-4000-8000-000000000006',
                 'abababab-0000-4000-8000-000000000010')
    order by id$$,
  $$values ('approved'::text), ('pending'), ('pending'), ('approved'), ('approved')$$,
  '断った操作は、申請の状態を変えない'
);


-- ---------------------------------------------------------------------
-- 承認・却下（主催者）：満員の承認は定員＋1（100まで）、開催開始後は不可
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'capacity_full', '満員のときは、定員を増やす指定なしでは承認できない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000002', 3)$$,
  'P0001', 'capacity_full', '増やした後の定員が今の定員＋1 と違えば承認できない');
select results_eq(
  $$select * from public.approve_application('abababab-0000-4000-8000-000000000002', 2)$$,
  $$values (true, 2)$$,
  '満員のときは、定員を1増やして承認でき、増やしたことと新しい定員を返す'
);
select results_eq(
  $$select e.capacity, (select count(*) from public.event_participants as ep
      where ep.event_id = e.id and ep.status = 'approved')
    from public.events as e where e.id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  $$values (2, 2::bigint)$$,
  '定員が2になり、承認済みは2人'
);
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000003', 2)$$,
  'P0001', 'capacity_full', '定員を増やした後は、古い定員の指定では承認できない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'invalid_status', '承認済みの申請は、もう一度承認できない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000009', 101)$$,
  'P0001', 'capacity_max', '定員100で満員の募集では承認できない（101 を指定しても）');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000004')$$,
  'P0001', 'event_closed', '開催開始後は承認できない');
select throws_ok($$select public.reject_application('abababab-0000-4000-8000-000000000004')$$,
  'P0001', 'event_closed', '開催開始後は却下できない');
select throws_ok($$select public.revoke_approval('abababab-0000-4000-8000-000000000005', 'other')$$,
  'P0001', 'event_closed', '開催開始後は承認を取り消せない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000007')$$,
  'P0001', 'application_not_found', '非表示の募集の申請は承認できない');
select throws_ok($$select public.approve_application('abababab-0000-4000-8000-000000000015')$$,
  'P0001', 'counterpart_unavailable', '停止中の申請者は承認できない（相手の事情のコード）');
reset role;
select is(
  (select capacity from public.events where id = 'eeeeeeee-0000-4000-8000-000000000007'), 100,
  '定員100の募集の定員は変わらない'
);

-- 満員の後にキャンセルがあれば、定員を増やさずに承認できる（8-2）
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.cancel_participation('abababab-0000-4000-8000-000000000001')$$,
  '承認済みの参加者はキャンセルできる');
select is_empty($$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  'キャンセルした後は住所を読めない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select results_eq(
  $$select * from public.approve_application('abababab-0000-4000-8000-000000000003', 3)$$,
  $$values (false, 2)$$,
  'キャンセルで空いた枠には、定員を増やす指定があっても増やさずに承認し、増やしていないことを返す'
);
select is((select capacity from public.events where id = 'eeeeeeee-0000-4000-8000-000000000002'), 2,
  '空きがあるときの承認では定員は変わらない');
select lives_ok($$select public.reject_application(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000002'
       and user_id = 'aaaaaaaa-0000-4000-8000-000000000005'))$$,
  '主催者は承認待ちを却下できる');
reset role;


-- ---------------------------------------------------------------------
-- 承認の取り消し（理由は記録するが参加者に見せない）とキャンセル、住所
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.revoke_approval('abababab-0000-4000-8000-000000000010', null)$$,
  'P0001', 'invalid_reason', '理由なしでは承認を取り消せない');
select throws_ok($$select public.revoke_approval('abababab-0000-4000-8000-000000000010', 'bogus')$$,
  'P0001', 'invalid_reason', '選択肢にない理由では取り消せない');
select throws_ok($$select public.revoke_approval('abababab-0000-4000-8000-000000000012', 'other')$$,
  'P0001', 'invalid_status', '承認待ちの申請は、承認の取り消しではなく却下で扱う');
select lives_ok($$select public.revoke_approval('abababab-0000-4000-8000-000000000010', 'not_matching')$$,
  '主催者は理由を付けて承認を取り消せる');
select throws_ok($$select public.reject_application('abababab-0000-4000-8000-000000000010')$$,
  'P0001', 'invalid_status', '取り消した申請は却下できない');
reset role;
select is((select revoke_reason from public.event_participants where id = 'abababab-0000-4000-8000-000000000010'),
  'not_matching', '取り消しの理由は記録される');

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is((select status from public.event_participants where id = 'abababab-0000-4000-8000-000000000010'),
  'revoked', '参加者は取り消されたことを読める');
select throws_ok($$select revoke_reason from public.event_participants where id = 'abababab-0000-4000-8000-000000000010'$$,
  '42501', null, '参加者は取り消しの理由を読めない');
select is_empty($$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000011'$$,
  '承認を取り消された後は住所を読めない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000011')$$,
  'P0001', 'reapply_not_allowed', '承認を取り消された募集には再申請できない');
select throws_ok($$select public.cancel_participation('abababab-0000-4000-8000-000000000010')$$,
  'P0001', 'invalid_status', '取り消された参加はキャンセルできない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.cancel_participation('abababab-0000-4000-8000-000000000005')$$,
  'P0001', 'event_closed', '開催開始後はキャンセルできない');
select throws_ok($$select public.retract_application('abababab-0000-4000-8000-000000000011')$$,
  'P0001', 'invalid_status', '承認済みは取り下げではなくキャンセルで扱う');
select lives_ok($$select public.cancel_participation('abababab-0000-4000-8000-000000000011')$$,
  'P2 は承認済みの参加をキャンセルできる');
select is_empty($$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000011'$$,
  'キャンセルした後は住所を読めない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000011'$$,
  '承認待ちの人は住所を読めない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.retract_application('abababab-0000-4000-8000-000000000004')$$,
  'P0001', 'event_closed', '開催開始後は取り下げできない');
reset role;


-- ---------------------------------------------------------------------
-- 再申請（取り下げ・キャンセルの後だけ。合計3回まで。却下の後は不可。Q-14）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$, '1回目の申請');
select lives_ok($$select public.retract_application(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000008' and status = 'pending'))$$,
  '承認待ちは取り下げできる');
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$, '取り下げの後、2回目の申請');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.approve_application(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000008'
       and user_id = 'aaaaaaaa-0000-4000-8000-000000000004' and status = 'pending'))$$,
  '2回目の申請を承認');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.cancel_participation(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000008' and status = 'approved'))$$,
  '承認の後にキャンセル');
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$, 'キャンセルの後、3回目の申請');
select is((select my_can_reapply from public.get_event('eeeeeeee-0000-4000-8000-000000000008')), false,
  '3回目の申請中は、再申請できないと返す');
select lives_ok($$select public.retract_application(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000008' and status = 'pending'))$$,
  '3回目も取り下げ');
select lives_ok($$select public.hide_my_participation(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000008' and attempt_no = 3))$$,
  '取り下げた行は一覧から削除できる');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$,
  'P0001', 'application_limit', '4回目の申請はできない（一覧から削除しても数は減らない）');
select results_eq(
  $$select attempt_no, status from public.event_participants
    where event_id = 'eeeeeeee-0000-4000-8000-000000000008' order by attempt_no$$,
  $$values (1::smallint, 'retracted'::text), (2::smallint, 'cancelled'), (3::smallint, 'retracted')$$,
  '申請の記録は3行残る'
);
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$, 'P2 の申請');
reset role;
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.reject_application(
    (select id from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000008'
       and user_id = 'aaaaaaaa-0000-4000-8000-000000000003'))$$,
  'P2 の申請を却下');
reset role;
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000008')$$,
  'P0001', 'reapply_not_allowed', '却下された募集には再申請できない');
reset role;


-- ---------------------------------------------------------------------
-- 申請の回数（1日20件。取り下げ・キャンセルしても減らない。直近24時間。14-2）
-- R は直近24時間に19件（取り下げ5件・キャンセル3件を含む）と、25時間前に1件
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000008", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.apply_to_event('dddddddd-0000-4000-8000-000000000021')$$,
  '直近24時間で20件目の申請はできる（25時間前の分は数えない）');
select throws_ok($$select public.apply_to_event('dddddddd-0000-4000-8000-000000000022')$$,
  'P0001', 'rate_limited', '21件目は断る（取り下げ・キャンセルした分も数える）');
select lives_ok($$select public.retract_application(
    (select id from public.event_participants where event_id = 'dddddddd-0000-4000-8000-000000000021'))$$,
  '取り下げる');
select lives_ok($$select public.hide_my_participation(
    (select id from public.event_participants where event_id = 'dddddddd-0000-4000-8000-000000000021'))$$,
  '一覧から削除する');
select throws_ok($$select public.apply_to_event('dddddddd-0000-4000-8000-000000000022')$$,
  'P0001', 'rate_limited', '取り下げ・一覧からの削除の後も、回数は減らない');
reset role;


-- ---------------------------------------------------------------------
-- 一覧から削除（hide_my_participation）と get_my_participations
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select results_eq(
  $$select event_id, status, is_hidden, title is null, can_hide from public.get_my_participations()
    where event_id in ('eeeeeeee-0000-4000-8000-000000000004', 'eeeeeeee-0000-4000-8000-000000000005',
                       'eeeeeeee-0000-4000-8000-000000000011')
    order by event_id$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000004'::uuid, 'approved'::text, false, false, true),
           ('eeeeeeee-0000-4000-8000-000000000005', 'approved', true, true, true),
           ('eeeeeeee-0000-4000-8000-000000000011', 'revoked', false, false, true)$$,
  '自分の申請：中止・取り消しは削除でき、非表示の募集は開催日時だけ（タイトルを返さない）'
);
select lives_ok($$select public.hide_my_participation('abababab-0000-4000-8000-000000000006')$$,
  '中止した募集の承認済みの行は削除できる');
select lives_ok($$select public.hide_my_participation('abababab-0000-4000-8000-000000000008')$$,
  '終了した募集の承認済みの行は削除できる');
select throws_ok($$select public.hide_my_participation('abababab-0000-4000-8000-000000000006')$$,
  'P0001', 'application_not_found', '削除済みの行はもう一度削除できない');
select throws_ok($$select public.hide_my_participation('abababab-0000-4000-8000-000000000004')$$,
  'P0001', 'not_hideable', '開催中の承認待ちは削除できない');
select is_empty(
  $$select 1 from public.get_my_participations()
    where event_id in ('eeeeeeee-0000-4000-8000-000000000004', 'eeeeeeee-0000-4000-8000-000000000006')$$,
  '削除した行は自分の一覧に出ない'
);
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.hide_my_participation('abababab-0000-4000-8000-000000000012')$$,
  'P0001', 'not_hideable', '開催前の承認待ちは削除できない');
select is(
  (select count(*) from public.get_my_participations() where event_id = 'eeeeeeee-0000-4000-8000-000000000008'),
  0::bigint,
  '募集ごとに今の行だけを返し、それを削除していれば出ない'
);
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is(
  (select status from public.list_event_applicants('eeeeeeee-0000-4000-8000-000000000004')
   where user_id = 'aaaaaaaa-0000-4000-8000-000000000002'),
  'approved', '本人が一覧から削除しても、主催者の応募者一覧は変わらない'
);
select results_eq(
  $$select l.status from public.list_event_applicants('eeeeeeee-0000-4000-8000-000000000008') as l
    where l.user_id = 'aaaaaaaa-0000-4000-8000-000000000004'$$,
  $$values ('retracted'::text)$$,
  '主催者の応募者一覧は、申請者ごとに今の行だけを返す'
);
reset role;


-- ---------------------------------------------------------------------
-- トリガー（4-5）：図にない状態の変化は、運営者の直接の変更でも断る
-- ---------------------------------------------------------------------
select throws_ok($$update public.event_participants set status = 'pending', decided_at = null
    where id = 'abababab-0000-4000-8000-000000000003'$$,
  'P0001', 'invalid_status_change', '承認済みから承認待ちに戻せない');
select throws_ok($$update public.event_participants set status = 'approved', cancelled_at = null
    where id = 'abababab-0000-4000-8000-000000000001'$$,
  'P0001', 'invalid_status_change', 'キャンセルから承認済みに戻せない');
select throws_ok($$update public.event_participants set status = 'approved', revoked_at = null, revoke_reason = null
    where id = 'abababab-0000-4000-8000-000000000010'$$,
  'P0001', 'invalid_status_change', '取り消しから承認済みに戻せない');
select throws_ok($$update public.event_participants set hidden_by_user_at = null
    where id = 'abababab-0000-4000-8000-000000000006'$$,
  'P0001', 'invalid_status_change', '一覧からの削除は戻せない');
select throws_ok($$update public.event_participants set user_id = 'aaaaaaaa-0000-4000-8000-000000000005'
    where id = 'abababab-0000-4000-8000-000000000012'$$,
  'P0001', 'immutable_column', '申請者は変えられない');
select throws_ok($$select pg_temp.app(gen_random_uuid(), 'eeeeeeee-0000-4000-8000-000000000001',
    'aaaaaaaa-0000-4000-8000-000000000004', 'pending', 4::smallint)$$,
  '23514', null, '4回目の行は CHECK で断る');
select throws_ok($$insert into public.event_participants (event_id, host_id, user_id, attempt_no, status, decided_at)
    values ('eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001',
            'aaaaaaaa-0000-4000-8000-000000000004', 1, 'approved', now())$$,
  'P0001', 'invalid_status_change', '承認済みの行を直接作れない');
select throws_ok($$select pg_temp.app(gen_random_uuid(), 'eeeeeeee-0000-4000-8000-000000000002',
    'aaaaaaaa-0000-4000-8000-000000000004', 'pending', 2::smallint)$$,
  '23505', null, '有効な申請が2件になる行は、部分一意インデックスで断る');
select throws_ok($$select pg_temp.app(gen_random_uuid(), 'eeeeeeee-0000-4000-8000-000000000001',
    'aaaaaaaa-0000-4000-8000-000000000001', 'pending')$$,
  '23514', null, '主催者の申請は CHECK で断る');


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩いポリシーを加えると、X が他人の申請を読めてしまう（上の「読めない」の試験が失敗する状態）
-- ---------------------------------------------------------------------
create policy zz_loose_event_participants on public.event_participants for select to authenticated using (true);

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select isnt_empty($$select 1 from public.event_participants
    where user_id <> 'aaaaaaaa-0000-4000-8000-000000000005' and host_id <> 'aaaaaaaa-0000-4000-8000-000000000005'$$,
  '緩いポリシーがあると、他人の申請が読める（試験が誤りを見つけられる）');
reset role;

select * from finish();

rollback;
