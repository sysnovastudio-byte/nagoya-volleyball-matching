-- 会話・メッセージの RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 5。docs/06 の4-7・4-8・5-6・5-7・8-3・14-4）
-- 必ず試すこと：
--   当事者以外は会話もメッセージも読めない／送信者を偽れない／期間後は送信できず読める／
--   上限を超えると断る（送信 1分10通・1時間60通、会話の開始 1日10件）／他人の既読を変えられない／
--   試験が誤りを見つけられる（わざと緩いポリシーを加えると、他人のメッセージが見える）
-- 同時の操作は supabase/tests/concurrency/conversations.mjs で行う（1つのトランザクションでは試せないため）
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- 01 H：主催者、02 P：承認済みの参加者、03 Q：承認待ち（e01）・却下（e02）、04 X：ほかの利用者、
-- 05 S：停止中（e07 の主催者）、06 R：会話の開始の回数・1分の送信の回数、07 N：プロフィールなし、
-- 08 T：1時間の送信の回数
-- e01：受付中、e02：開催中、e03：8日前に終了（期間の後）、e04：中止、e05：非表示、e06：6日前に終了（期間内）、
-- e07：S の募集、d01〜d11：回数の試験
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

create function pg_temp.event(p_id uuid, p_host uuid, p_starts_at timestamptz)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id
  )
  values (
    p_id, p_host, 'バレー ' || left(p_id::text, 8), p_starts_at, p_starts_at + interval '2 hours',
    'nagoya', 'naka', array['beginner'], 10, 500, gen_random_uuid()
  );
end;
$$;

create function pg_temp.app(p_id uuid, p_event uuid, p_user uuid, p_status text)
  returns void
  language plpgsql
as $$
begin
  insert into public.event_participants (id, event_id, host_id, user_id, attempt_no, status)
  select p_id, e.id, e.host_id, p_user, 1, 'pending' from public.events as e where e.id = p_event;
  if p_status <> 'pending' then
    update public.event_participants set status = p_status, decided_at = now() where id = p_id;
  end if;
end;
$$;

-- 会話を作る（started_by は問い合わせた人。p_host_started なら主催者）
create function pg_temp.conv(p_id uuid, p_event uuid, p_inquirer uuid, p_host_started boolean default false,
  p_created_at timestamptz default now())
  returns void
  language plpgsql
as $$
begin
  insert into public.conversations (id, event_id, host_id, inquirer_id, started_by, created_at)
  select p_id, e.id, e.host_id, p_inquirer, case when p_host_started then e.host_id else p_inquirer end, p_created_at
  from public.events as e where e.id = p_event;
end;
$$;

create function pg_temp.msg(p_conv uuid, p_sender uuid, p_body text, p_created_at timestamptz default clock_timestamp())
  returns void
  language plpgsql
as $$
begin
  insert into public.messages (conversation_id, sender_id, body, client_request_id, created_at)
  values (p_conv, p_sender, p_body, gen_random_uuid(), p_created_at);
  update public.conversations set last_message_at = p_created_at where id = p_conv;
end;
$$;

do $$
declare
  i integer;
begin
  for i in 1..8 loop
    perform pg_temp.signup(('aaaaaaaa-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid);
  end loop;
end
$$;

insert into public.profiles (user_id, nickname, experience_level)
select u.id, 'ひと' || right(u.id::text, 2), 'beginner'
from public.users as u
where u.id <> 'aaaaaaaa-0000-4000-8000-000000000007';

do $$
declare
  i integer;
begin
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '2 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '1 hour');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '8 days 2 hours');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '3 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000005', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '5 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000006', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '6 days 2 hours');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000007', 'aaaaaaaa-0000-4000-8000-000000000005', now() + interval '2 days');
  for i in 1..11 loop
    perform pg_temp.event(('dddddddd-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid,
      'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '5 days');
  end loop;

  perform pg_temp.app('abababab-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000003', 'pending');
  perform pg_temp.app('abababab-0000-4000-8000-000000000002', 'eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000003', 'rejected');
  perform pg_temp.app('abababab-0000-4000-8000-000000000003', 'eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000004', 'eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');
  perform pg_temp.app('abababab-0000-4000-8000-000000000005', 'eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000002', 'approved');

  -- c01：e01 の H と P（P が開始、P と H のメッセージ）。c03：期間の後。c06：期間内。cs：停止中の S との会話
  perform pg_temp.conv('cccccccc-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000002');
  perform pg_temp.msg('cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000002', 'こんにちは');
  perform pg_temp.msg('cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', 'どうぞ');
  perform pg_temp.conv('cccccccc-0000-4000-8000-000000000003', 'eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000002');
  perform pg_temp.msg('cccccccc-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000002', 'ありがとう');
  perform pg_temp.conv('cccccccc-0000-4000-8000-000000000006', 'eeeeeeee-0000-4000-8000-000000000006', 'aaaaaaaa-0000-4000-8000-000000000002', true);
  perform pg_temp.msg('cccccccc-0000-4000-8000-000000000006', 'aaaaaaaa-0000-4000-8000-000000000001', 'おつかれさま');
  perform pg_temp.conv('cccccccc-0000-4000-8000-000000000007', 'eeeeeeee-0000-4000-8000-000000000007', 'aaaaaaaa-0000-4000-8000-000000000002');
  perform pg_temp.msg('cccccccc-0000-4000-8000-000000000007', 'aaaaaaaa-0000-4000-8000-000000000002', '質問です');

  -- R：d01〜d10 で会話を開始（d01 は25時間前。直近24時間は9件）。d01 の会話に、直近1分の R の送信が9通
  for i in 1..10 loop
    perform pg_temp.conv(('cccccccc-0000-4000-8000-0000000001' || lpad(i::text, 2, '0'))::uuid,
      ('dddddddd-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid, 'aaaaaaaa-0000-4000-8000-000000000006',
      false, case when i = 1 then now() - interval '25 hours' else now() end);
  end loop;
  for i in 1..9 loop
    perform pg_temp.msg('cccccccc-0000-4000-8000-000000000101', 'aaaaaaaa-0000-4000-8000-000000000006',
      'r' || i, clock_timestamp() - interval '20 seconds');
  end loop;

  -- T：e01 の会話に、直近1時間（1分より前）の送信が59通
  perform pg_temp.conv('cccccccc-0000-4000-8000-000000000008', 'eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000008');
  for i in 1..59 loop
    perform pg_temp.msg('cccccccc-0000-4000-8000-000000000008', 'aaaaaaaa-0000-4000-8000-000000000008',
      't' || i, clock_timestamp() - interval '30 minutes');
  end loop;
end
$$;

update public.events set status = 'cancelled', cancelled_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000004';
update public.events set hidden_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000005';
update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000005';


-- ---------------------------------------------------------------------
-- 権限（06の6-1）
-- ---------------------------------------------------------------------
select ok(
  not has_table_privilege('anon', 'public.conversations', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('anon', 'public.messages', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.conversations', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.messages', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  '未ログイン・service_role には、会話・メッセージの権限がない'
);
select ok(
  has_column_privilege('authenticated', 'public.conversations', 'last_message_at', 'SELECT')
  and not has_column_privilege('authenticated', 'public.conversations', 'host_last_read_seq', 'SELECT')
  and not has_column_privilege('authenticated', 'public.conversations', 'inquirer_last_read_seq', 'SELECT')
  and not has_table_privilege('authenticated', 'public.conversations', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'ログイン済みは conversations を SELECT だけ（既読の位置を除く）'
);
select ok(
  has_column_privilege('authenticated', 'public.messages', 'body', 'SELECT')
  and not has_column_privilege('authenticated', 'public.messages', 'client_request_id', 'SELECT')
  and not has_table_privilege('authenticated', 'public.messages', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'ログイン済みは messages を SELECT だけ（client_request_id を除く）'
);
select is_empty(
  $$select a.name from pg_proc as p
    cross join lateral unnest(p.proargnames) as a (name)
    where p.oid = 'public.send_message(uuid, text, uuid)'::regprocedure and a.name like '%sender%'$$,
  'send_message は送信者を引数で受け取らない'
);
select is_empty(
  $$select a.name from pg_proc as p
    cross join lateral unnest(p.proargnames) as a (name)
    where p.oid = 'public.get_my_conversations(uuid, integer, integer)'::regprocedure and a.name like '%last_read%'$$,
  'get_my_conversations は既読の位置を返さない'
);
select ok(
  not has_function_privilege('authenticated', 'private.is_counterpart_available(uuid, uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.send_period_end(timestamptz)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.check_message_sender()', 'EXECUTE'),
  '相手の判定・期間・トリガーの部品は、外から実行できない'
);


-- ---------------------------------------------------------------------
-- 未ログイン（anon）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"role": "anon"}';
set local role anon;
select throws_ok($$select * from public.conversations$$, '42501', null, '未ログインは会話を読めない');
select throws_ok($$select * from public.messages$$, '42501', null, '未ログインはメッセージを読めない');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000001')$$, '42501', null,
  '未ログインは会話を始められない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', 'x', gen_random_uuid())$$,
  '42501', null, '未ログインは送信できない');
reset role;


-- ---------------------------------------------------------------------
-- 当事者以外は読めない（5-7、8-3）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.conversations$$, 'X は他人の会話を1件も読めない');
select is_empty($$select 1 from public.messages$$, 'X は他人のメッセージを1件も読めない');
select is_empty($$select 1 from public.get_my_conversations('cccccccc-0000-4000-8000-000000000001')$$,
  'X は会話の ID を指定しても、他人の会話を得られない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', '割り込み', gen_random_uuid())$$,
  'P0001', 'cannot_send', 'X は他人の会話に送信できない');
select lives_ok($$select public.mark_conversation_read('cccccccc-0000-4000-8000-000000000001', 999999999)$$,
  'X が他人の会話を既読にしても失敗にしない（何もしない）');
reset role;

select results_eq(
  $$select host_last_read_seq, inquirer_last_read_seq from public.conversations where id = 'cccccccc-0000-4000-8000-000000000001'$$,
  $$values (0::bigint, 0::bigint)$$,
  '当事者でない人は、既読の位置を変えられない'
);

-- 停止中の S は、自分が当事者の会話も読めない
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.conversations$$, '停止中の人は、自分の会話も表から読めない');
select is_empty($$select 1 from public.messages$$, '停止中の人は、自分のメッセージも表から読めない');
select throws_ok($$select * from public.get_my_conversations()$$, 'P0001', 'not_allowed', '停止中の人は会話一覧を得られない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000007', 'x', gen_random_uuid())$$,
  'P0001', 'not_allowed', '停止中の人は送信できない');
reset role;


-- ---------------------------------------------------------------------
-- 当事者（P）：読める・送れる・送信者を偽れない
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is((select count(*) from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'),
  2::bigint, 'P は自分の会話のメッセージを読める');
select throws_ok($$select host_last_read_seq from public.conversations$$, '42501', null, '相手の既読の列は読めない');
select throws_ok($$select client_request_id from public.messages$$, '42501', null, 'client_request_id の列は読めない');
select throws_ok($$insert into public.messages (conversation_id, sender_id, body, client_request_id)
    values ('cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', 'なりすまし', gen_random_uuid())$$,
  '42501', null, '当事者でも、表に直接追加できない（送信者を偽れない）');
select throws_ok($$update public.conversations set host_id = 'aaaaaaaa-0000-4000-8000-000000000002'
    where id = 'cccccccc-0000-4000-8000-000000000001'$$, '42501', null, '会話を直接書き換えられない');
select throws_ok($$delete from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'$$,
  '42501', null, 'メッセージを削除できない');

select results_eq(
  $$select role, partner_nickname, partner_is_withdrawn, is_hidden, title, within_send_period, has_unread
    from public.get_my_conversations('cccccccc-0000-4000-8000-000000000001')$$,
  $$values ('inquirer'::text, 'ひと01'::text, false, false, 'バレー eeeeeeee'::text, true, true)$$,
  '会話の見出し：立場・相手・募集・送信できる期間・未読あり（相手のメッセージを未読）'
);

select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', '参加します',
    '11111111-0000-4000-8000-000000000001')$$, 'P は送信できる');
select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', '参加します',
    '11111111-0000-4000-8000-000000000001')$$, '同じ client_request_id の再送も成功する');
select is((select count(*) from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'),
  3::bigint, '再送でメッセージは増えない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000006', '別の会話',
    '11111111-0000-4000-8000-000000000001')$$, 'P0001', 'invalid_argument',
  '別の会話に同じ client_request_id は使えない');
select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', repeat('あ', 1000), gen_random_uuid())$$,
  '1,000文字は送れる');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', repeat('あ', 1001), gen_random_uuid())$$,
  'P0001', 'invalid_body', '1,001文字は送れない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', E'  \n ', gen_random_uuid())$$,
  'P0001', 'invalid_body', '空白だけは送れない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', null, gen_random_uuid())$$,
  'P0001', 'invalid_body', '本文なしは送れない');

-- 期間：終了の6日後は送れる、8日後は送れないが読める
select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000006', 'また参加したいです', gen_random_uuid())$$,
  '終了から7日以内は送信できる');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000003', 'まだ送れる？', gen_random_uuid())$$,
  'P0001', 'cannot_send', '終了から7日を過ぎると送信できない');
select is((select count(*) from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000003'),
  1::bigint, '期間の後も、メッセージは読める');
select results_eq(
  $$select within_send_period from public.get_my_conversations('cccccccc-0000-4000-8000-000000000003')$$,
  $$values (false)$$, '期間の後の会話は、送信できる期間の外と返す'
);

-- 相手の事情（停止中）は期間と同じコード
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000007', 'こんにちは', gen_random_uuid())$$,
  'P0001', 'cannot_send', '相手が停止中なら送信できない（期間と同じコード）');
reset role;

select is(
  (select sender_id from public.messages where client_request_id = '11111111-0000-4000-8000-000000000001'),
  'aaaaaaaa-0000-4000-8000-000000000002'::uuid, '送信者は、ログイン中の人（P）になる'
);
select is(
  (select last_message_at from public.conversations where id = 'cccccccc-0000-4000-8000-000000000001'),
  (select max(created_at) from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'),
  '最後のメッセージの日時が更新される'
);
select ok(
  (select bool_and(ok) from (
    select (lag(created_at) over (order by seq)) is null or lag(created_at) over (order by seq) <= created_at as ok
    from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'
  ) as s),
  '会話の中で seq と created_at の順がそろう'
);

-- 運営者の手作業の誤りへの備え（トリガー）
select throws_ok($$insert into public.messages (conversation_id, sender_id, body, client_request_id)
    values ('cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000004', '割り込み', gen_random_uuid())$$,
  'P0001', 'invalid_sender', '当事者でない人を送信者にした追加は、特権でも断る');
select throws_ok($$update public.messages set body = '書き換え' where conversation_id = 'cccccccc-0000-4000-8000-000000000001'$$,
  'P0001', 'update_not_allowed', 'メッセージは特権でも編集できない');
select throws_ok($$update public.conversations set inquirer_id = 'aaaaaaaa-0000-4000-8000-000000000004'
    where id = 'cccccccc-0000-4000-8000-000000000001'$$, 'P0001', 'immutable_column', '会話の当事者は変えられない');


-- ---------------------------------------------------------------------
-- 既読（14-4）：自分の側だけ。小さくならず、会話にある seq を超えない
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.mark_conversation_read('cccccccc-0000-4000-8000-000000000001', 9000000000000000000)$$,
  'P は自分の会話を既読にできる');
select results_eq($$select has_unread from public.get_my_conversations('cccccccc-0000-4000-8000-000000000001')$$,
  $$values (false)$$, '既読にすると、P の未読ありが消える');
select lives_ok($$select public.mark_conversation_read('cccccccc-0000-4000-8000-000000000001', 0)$$,
  '小さい値を渡しても失敗にしない');
reset role;

select results_eq(
  $$select host_last_read_seq, inquirer_last_read_seq from public.conversations where id = 'cccccccc-0000-4000-8000-000000000001'$$,
  $$select 0::bigint, max(seq) from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'$$,
  'P の既読は会話の最後の seq まで（超えず、小さくならない）。H の既読は変わらない'
);

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select results_eq($$select role, has_unread from public.get_my_conversations('cccccccc-0000-4000-8000-000000000001')$$,
  $$values ('host'::text, true)$$, 'H の未読ありは、P が読んでも残る（相手の既読に左右されない）');
reset role;


-- ---------------------------------------------------------------------
-- 会話の開始（DB-10・DB-29）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000001')$$, '申請前の質問を始められる');
select is(public.start_conversation('eeeeeeee-0000-4000-8000-000000000001'),
  (select id from public.conversations where event_id = 'eeeeeeee-0000-4000-8000-000000000001'
     and inquirer_id = 'aaaaaaaa-0000-4000-8000-000000000004'),
  'もう一度始めると、同じ会話を返す（会話は募集ごと・問い合わせた人ごとに1つ）');
select is((select count(*) from public.get_my_conversations()
    where event_id = 'eeeeeeee-0000-4000-8000-000000000001'), 1::bigint,
  '始めた人の一覧には、メッセージのない会話も出る');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'cannot_send', '申請前の質問は、開催開始後に始められない');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000004')$$,
  'P0001', 'cannot_send', '申請前の質問は、中止の募集で始められない');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000005')$$,
  'P0001', 'cannot_send', '非表示の募集では始められない');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000007')$$,
  'P0001', 'cannot_send', '相手（主催者）が停止中なら始められない（期限と同じコード）');
select throws_ok($$select public.start_conversation(p_participant_id => 'abababab-0000-4000-8000-000000000001')$$,
  'P0001', 'cannot_send', '主催者でない人は、申請の ID で始められない');
select throws_ok($$select public.start_conversation()$$, 'P0001', 'invalid_argument', '引数なしは断る');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.get_my_conversations() where partner_id = 'aaaaaaaa-0000-4000-8000-000000000004'$$,
  'メッセージのない会話は、相手（主催者）の一覧に出ない（DB-29）');
select isnt_empty($$select 1 from public.get_my_conversations(
    (select id from public.conversations where inquirer_id = 'aaaaaaaa-0000-4000-8000-000000000004'))$$,
  '相手も、会話の ID を指定すれば開ける');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'cannot_send', '主催者は、自分の募集の ID で会話を始められない');
select lives_ok($$select public.start_conversation(p_participant_id => 'abababab-0000-4000-8000-000000000001')$$,
  '主催者は、承認待ちの人との会話を始められる');
select throws_ok($$select public.start_conversation(p_participant_id => 'abababab-0000-4000-8000-000000000002')$$,
  'P0001', 'cannot_send', '主催者は、却下した人との会話を始められない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select is_empty($$select 1 from public.get_my_conversations()$$,
  '主催者が始めたメッセージのない会話は、相手（Q）の一覧に出ない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000002')$$,
  '承認済みの参加者は、開催中でも始められる');
select lives_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000004')$$,
  '承認済みの参加者は、中止の募集でも期間内なら始められる');
select is(public.start_conversation('eeeeeeee-0000-4000-8000-000000000003'), 'cccccccc-0000-4000-8000-000000000003'::uuid,
  'すでにある会話は、期間の後でも返す（過去の会話を開ける）');
select is(public.start_conversation('eeeeeeee-0000-4000-8000-000000000007'), 'cccccccc-0000-4000-8000-000000000007'::uuid,
  'すでにある会話は、相手が停止中でも返す（拒否から相手の事情を推測させない）');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000007", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'profile_required', 'プロフィールのない人は始められない');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'not_allowed', '停止中の人は始められない');
reset role;


-- ---------------------------------------------------------------------
-- 回数（Q-10）：会話の開始 1日10件、送信 1分10通・1時間60通
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000006", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select public.start_conversation('dddddddd-0000-4000-8000-000000000011')$$,
  '直近24時間に9件なら、10件目を始められる（25時間前の分は数えない）');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'rate_limited', '直近24時間に10件始めると、11件目は断る');
select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000101', 'r10', gen_random_uuid())$$,
  '直近1分に9通なら、10通目を送れる');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000101', 'r11', gen_random_uuid())$$,
  'P0001', 'rate_limited', '直近1分に10通送ると、11通目は断る');
reset role;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000008", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000008', 't60', gen_random_uuid())$$,
  '直近1時間に59通なら、60通目を送れる');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000008', 't61', gen_random_uuid())$$,
  'P0001', 'rate_limited', '直近1時間に60通送ると、61通目は断る');
reset role;

-- 回数は相手の事情より先に判定する（上限の案内から停止・ブロックを推測させない。5-7）
update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000001';
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000008", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000008', 't62', gen_random_uuid())$$,
  'P0001', 'rate_limited', '上限に達していれば、相手が停止中でも回数の上限を返す');
reset role;
update public.users set status = 'active' where id = 'aaaaaaaa-0000-4000-8000-000000000001';


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩いポリシーを加えると、X が他人のメッセージ・会話を読めてしまう（上の「読めない」の試験が失敗する状態）
-- ---------------------------------------------------------------------
create policy zz_loose_messages on public.messages for select to authenticated using (true);
create policy zz_loose_conversations on public.conversations for select to authenticated using (true);

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select isnt_empty($$select 1 from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'$$,
  '緩いポリシーがあると、他人のメッセージが読める（試験が誤りを見つけられる）');
select isnt_empty($$select 1 from public.conversations where id = 'cccccccc-0000-4000-8000-000000000001'$$,
  '緩いポリシーがあると、他人の会話が読める（試験が誤りを見つけられる）');
reset role;

select * from finish();

rollback;
