-- ブロックの RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 6。docs/06 の4-9・5-0・5-3・6-4・8-3、docs/11 の3-1）
-- 必ず試すこと：
--   自分のブロックしか読めない・変えられない／ブロックされた側は自分がブロックされているか分からない／
--   ブロック中の送信・会話の開始・申請の拒否（両方向）／すでにある会話・申請は残る（承認もできる）／
--   解除で元に戻る／自分自身をブロックできない／
--   試験が誤りを見つけられる（わざと緩いポリシーを加えると、ブロックされた側が相手のブロックを読める）
-- 同時の操作は supabase/tests/concurrency/blocks.mjs で行う（1つのトランザクションでは試せないため）
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- 01 H：主催者、02 P：参加者、03 X：ほかの利用者、04 N：プロフィールなし、05 S：停止中
-- e01：c01（H と P の会話）の募集、e02：申請・会話の開始を試す募集、e03：P の承認待ちの申請（ap03）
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

create function pg_temp.event(p_id uuid, p_host uuid)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id
  )
  values (
    p_id, p_host, 'バレー ' || left(p_id::text, 8), now() + interval '2 days', now() + interval '2 days 2 hours',
    'nagoya', 'naka', array['beginner'], 10, 500, gen_random_uuid()
  );
end;
$$;

-- 利用者を切り替える（n は ID の末尾の番号）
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

do $$
declare
  i integer;
begin
  for i in 1..5 loop
    perform pg_temp.signup(('aaaaaaaa-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid);
  end loop;
end
$$;

insert into public.profiles (user_id, nickname, experience_level)
select u.id, 'ひと' || right(u.id::text, 2), 'beginner'
from public.users as u
where u.id <> 'aaaaaaaa-0000-4000-8000-000000000004';

select pg_temp.event('eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000001');
select pg_temp.event('eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001');

insert into public.event_participants (id, event_id, host_id, user_id, attempt_no, status)
values ('abababab-0000-4000-8000-000000000003', 'eeeeeeee-0000-4000-8000-000000000003',
  'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000002', 1, 'pending');

insert into public.conversations (id, event_id, host_id, inquirer_id, started_by)
values ('cccccccc-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001',
  'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000002');
insert into public.messages (conversation_id, sender_id, body, client_request_id)
values ('cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000002', 'こんにちは', gen_random_uuid());
update public.conversations set last_message_at = now() where id = 'cccccccc-0000-4000-8000-000000000001';

update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000005';


-- ---------------------------------------------------------------------
-- 権限（06の6-1）
-- ---------------------------------------------------------------------
select ok(
  not has_table_privilege('anon', 'public.blocks', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.blocks', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  '未ログイン・service_role には、blocks の権限がない'
);
select ok(
  has_table_privilege('authenticated', 'public.blocks', 'SELECT')
  and not has_table_privilege('authenticated', 'public.blocks', 'INSERT,UPDATE,DELETE,TRUNCATE'),
  'ログイン済みは blocks を SELECT だけ（追加・解除は関数だけ）'
);
select ok(
  not has_function_privilege('anon', 'public.block_user(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.unblock_user(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'private.set_block(uuid, boolean)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'private.is_counterpart_available(uuid, uuid)', 'EXECUTE'),
  '未ログインはブロックの関数を実行できず、ブロックの判定は外から実行できない'
);
select is_empty(
  $$select a.name from pg_proc as p
    cross join lateral unnest(p.proargnames) as a (name)
    where p.oid = 'public.block_user(uuid)'::regprocedure and a.name like '%blocker%'$$,
  'block_user はブロックする人を引数で受け取らない'
);


-- ---------------------------------------------------------------------
-- 未ログイン（anon）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"role": "anon"}';
set local role anon;
select throws_ok($$select * from public.blocks$$, '42501', null, '未ログインは blocks を読めない');
select throws_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000001')$$, '42501', null,
  '未ログインはブロックできない');
reset role;


-- ---------------------------------------------------------------------
-- 引数・本人の検証
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select throws_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000002')$$, 'P0001', 'invalid_argument',
  '自分自身はブロックできない');
select throws_ok($$select public.block_user(null)$$, 'P0001', 'invalid_argument', 'null はブロックできない');
select throws_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-0000000000ff')$$, 'P0001', 'user_not_found',
  'ない利用者はブロックできない');
reset role;
select is((select count(*)::int from public.blocks), 0, '断った操作ではブロックはできていない');

select pg_temp.as_user(5);
set local role authenticated;
select throws_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000001')$$, 'P0001', 'not_allowed',
  '停止中はブロックできない');
reset role;

select pg_temp.as_user(4);
set local role authenticated;
select lives_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000003')$$,
  'プロフィールが未登録でもブロックできる（SD-14）');
select lives_ok($$select public.unblock_user('aaaaaaaa-0000-4000-8000-000000000003')$$, '解除もできる');
reset role;


-- ---------------------------------------------------------------------
-- P が H をブロックする：読める・変えられるのは自分のブロックだけ
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select lives_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000001')$$, 'P は H をブロックできる');
select lives_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000001')$$, '同じブロックの繰り返しは何もしない');
select results_eq($$select blocker_id, blocked_id from public.blocks$$,
  $$values ('aaaaaaaa-0000-4000-8000-000000000002'::uuid, 'aaaaaaaa-0000-4000-8000-000000000001'::uuid)$$,
  'P は自分のブロックを読める（相手のプロフィールで「ブロック中」を示せる）');
select throws_ok($$insert into public.blocks (blocker_id, blocked_id)
  values ('aaaaaaaa-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000003')$$, '42501', null,
  '表に直接ブロックを加えられない');
select throws_ok($$delete from public.blocks$$, '42501', null, '表から直接ブロックを消せない');
reset role;

select pg_temp.as_user(1);
set local role authenticated;
select is_empty($$select 1 from public.blocks$$, 'ブロックされた H は、自分がブロックされていることを読めない');
select lives_ok($$select public.unblock_user('aaaaaaaa-0000-4000-8000-000000000002')$$,
  'H が P の解除を呼んでも、失敗の形でブロックを知らせない');
reset role;
select is((select count(*)::int from public.blocks
  where blocker_id = 'aaaaaaaa-0000-4000-8000-000000000002'), 1, 'H は P のブロックを解除できない');

select pg_temp.as_user(3);
set local role authenticated;
select is_empty($$select 1 from public.blocks$$, 'ほかの利用者は他人のブロックを読めない');
reset role;

update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000002';
select pg_temp.as_user(2);
set local role authenticated;
select is_empty($$select 1 from public.blocks$$, '停止中は自分のブロックも読めない');
reset role;
update public.users set status = 'active' where id = 'aaaaaaaa-0000-4000-8000-000000000002';


-- ---------------------------------------------------------------------
-- P が H をブロック中：送信・新しい会話・申請は両方向とも断る。すでにある会話・申請は残る
-- 拒否のコードは、相手の停止・退会と同じ（cannot_send・counterpart_unavailable）
-- ---------------------------------------------------------------------
select pg_temp.as_user(2);
set local role authenticated;
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', 'x', gen_random_uuid())$$,
  'P0001', 'cannot_send', 'ブロックした P は送信できない');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'cannot_send', 'ブロックした P は新しい会話を始められない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'counterpart_unavailable', 'ブロックした P は申請できない');
select is(public.start_conversation('eeeeeeee-0000-4000-8000-000000000001'), 'cccccccc-0000-4000-8000-000000000001'::uuid,
  'すでにある会話は開ける');
select isnt_empty($$select 1 from public.messages where conversation_id = 'cccccccc-0000-4000-8000-000000000001'$$,
  'これまでのメッセージは読める');
reset role;

select pg_temp.as_user(1);
set local role authenticated;
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', 'x', gen_random_uuid())$$,
  'P0001', 'cannot_send', 'ブロックされた H も送信できない');
select throws_ok($$select public.start_conversation(p_participant_id => 'abababab-0000-4000-8000-000000000003')$$,
  'P0001', 'cannot_send', 'ブロックされた H も新しい会話を始められない');
select isnt_empty(
  $$select 1 from public.get_my_conversations() where conversation_id = 'cccccccc-0000-4000-8000-000000000001'$$,
  'ブロックされた H の会話一覧にも、すでにある会話が残る');
select lives_ok($$select public.approve_application('abababab-0000-4000-8000-000000000003')$$,
  'すでにある申請は、ブロック中でも承認できる（11の3-1）');
reset role;
select is((select status from public.event_participants where id = 'abababab-0000-4000-8000-000000000003'), 'approved',
  '承認された');

-- 逆の向き（H が P をブロック）
delete from public.blocks;
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000002')$$, 'H は P をブロックできる');
reset role;
select pg_temp.as_user(2);
set local role authenticated;
select is_empty($$select 1 from public.blocks$$, 'ブロックされた P は、自分がブロックされていることを読めない');
select throws_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'counterpart_unavailable', 'ブロックされた P は申請できない');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', 'x', gen_random_uuid())$$,
  'P0001', 'cannot_send', 'ブロックされた P は送信できない');
select throws_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000002')$$,
  'P0001', 'cannot_send', 'ブロックされた P は新しい会話を始められない');
select lives_ok($$select public.block_user('aaaaaaaa-0000-4000-8000-000000000001')$$,
  'ブロックされた P も H をブロックでき、失敗の形で先のブロックを知らせない');
select results_eq($$select blocked_id from public.blocks$$, $$values ('aaaaaaaa-0000-4000-8000-000000000001'::uuid)$$,
  'P が読めるのは自分のブロックだけ');
select lives_ok($$select public.unblock_user('aaaaaaaa-0000-4000-8000-000000000001')$$, 'P は自分のブロックを解除できる');
select throws_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', 'x', gen_random_uuid())$$,
  'P0001', 'cannot_send', 'P が解除しても、H のブロックが残る間は送信できない');
reset role;


-- ---------------------------------------------------------------------
-- 解除で元に戻る
-- ---------------------------------------------------------------------
select pg_temp.as_user(1);
set local role authenticated;
select lives_ok($$select public.unblock_user('aaaaaaaa-0000-4000-8000-000000000002')$$, 'H は解除できる');
select lives_ok($$select public.unblock_user('aaaaaaaa-0000-4000-8000-000000000002')$$, '解除の繰り返しは何もしない');
select is_empty($$select 1 from public.blocks$$, '解除した後、H のブロックはない');
reset role;
select pg_temp.as_user(2);
set local role authenticated;
select lives_ok($$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', '解除後', gen_random_uuid())$$,
  '解除の後は送信できる');
select lives_ok($$select public.apply_to_event('eeeeeeee-0000-4000-8000-000000000002')$$, '解除の後は申請できる');
select lives_ok($$select public.start_conversation('eeeeeeee-0000-4000-8000-000000000002')$$,
  '解除の後は新しい会話を始められる');
reset role;


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩いポリシーを加えると、ブロックされた H が P のブロックを読めてしまう（上の「読めない」の試験が失敗する状態）
-- ---------------------------------------------------------------------
insert into public.blocks (blocker_id, blocked_id)
values ('aaaaaaaa-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000001');
create policy zz_loose_blocks on public.blocks for select to authenticated using (true);

select pg_temp.as_user(1);
set local role authenticated;
select isnt_empty($$select 1 from public.blocks$$,
  '緩いポリシーがあると、ブロックされた側が相手のブロックを読める（試験が誤りを見つけられる）');
reset role;

select * from finish();

rollback;
