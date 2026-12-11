-- 退会・保守の関数の試験（docs/13 の PR 9。docs/06 の5-8・5-15・7-1・8-5・14-5〜14-8、docs/11 の3-4・4-8）
-- 必ず試すこと：
--   本人以外は退会させられない（利用者・未ログインはサーバー専用の関数を呼べない。運営者の関数はどのロールも呼べない）／
--   開催前の募集がある主催者は断る／停止中の人は自分で退会できず、運営者は受け付けられる／
--   退会後に住所・生年月日・写真の記録・プロフィール・本人の通知が残らない／応募・参加が取り消され、主催者へ通知される／
--   退会した人の会話の相手は「退会した」と見える／認証アカウントの削除後も users が残る（12-1 の#7）／
--   期限前のデータは消えない（通知・通報・非表示の写真・未認証のアカウント）／
--   試験が誤りを見つけられる（わざと緩くすると、上の「呼べない」「断る」が成り立たなくなる）
-- パスワードの再入力は Edge Function の試験（supabase/tests/functions/withdraw_account.mjs）、
-- 同時の操作は supabase/tests/concurrency/withdrawal.mjs で行う
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);
-- 試験の部品（pg_temp の関数）を利用者のロールからも呼べるよう、このトランザクションの間だけ既定の権限を戻す（02_grants.sql）
alter default privileges for role postgres grant execute on functions to public;

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- 01 H：主催者、02 P：退会する参加者、03 Q：ほかの人、04 W：開催前の募集の主催者、05 S：停止中、06 A：管理者、
-- 07 K：終わった募集の主催者（写真あり）で退会する、08 U：未認証（31日前）、09 V：未認証（29日前）、10 C：認証済み（31日前）
-- e01：H の開催前（P 承認済み）、e02：H の終わった募集（P 承認済み）、e03：H の開催前（P 承認待ち）、
-- e04：W の開催前、e05：K の終わった募集（住所・写真2枚）、e06：H の非表示（366日前）、e07：H の非表示（364日前）
-- c01：e01 の H と P の会話
-- ---------------------------------------------------------------------
create function pg_temp.uid(p_n integer)
  returns uuid
  language sql
as $$
  select ('bbbbbbbb-0000-4000-8000-0000000000' || lpad(p_n::text, 2, '0'))::uuid;
$$;

create function pg_temp.eid(p_n integer)
  returns uuid
  language sql
as $$
  select ('eeeeeeee-0000-4000-8000-0000000000' || lpad(p_n::text, 2, '0'))::uuid;
$$;

create function pg_temp.signup(p_n integer, p_created_at timestamptz default now(), p_confirmed boolean default true)
  returns void
  language plpgsql
as $$
begin
  insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data, created_at, email_confirmed_at)
  values (
    '00000000-0000-0000-0000-000000000000', pg_temp.uid(p_n), 'authenticated', 'authenticated',
    pg_temp.uid(p_n)::text || '@example.test',
    jsonb_build_object(
      'birthdate', '1990-01-01',
      'agreements', jsonb_build_object('terms', '2026-12-01', 'privacy', '2026-12-01', 'message_review', '2026-12-01')
    ),
    p_created_at, case when p_confirmed then p_created_at end
  );
end;
$$;

create function pg_temp.event(p_n integer, p_host integer, p_starts_at timestamptz)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id
  )
  values (
    pg_temp.eid(p_n), pg_temp.uid(p_host), 'バレー ' || p_n, p_starts_at, p_starts_at + interval '2 hours',
    'nagoya', 'naka', array['beginner'], 10, 500, gen_random_uuid()
  );
  insert into public.event_locations (event_id, address) values (pg_temp.eid(p_n), '名古屋市中区 秘密の住所 ' || p_n);
end;
$$;

create function pg_temp.app(p_event integer, p_n integer, p_status text)
  returns void
  language plpgsql
as $$
begin
  insert into public.event_participants (event_id, host_id, user_id, attempt_no, status)
  select e.id, e.host_id, pg_temp.uid(p_n), 1, 'pending' from public.events as e where e.id = pg_temp.eid(p_event);
  if p_status = 'approved' then
    update public.event_participants set status = 'approved', decided_at = now()
    where event_id = pg_temp.eid(p_event) and user_id = pg_temp.uid(p_n);
  end if;
end;
$$;

-- 写真の記録と、Storage のファイル（本体・小さい版）
create function pg_temp.photo(p_event integer, p_sort integer, p_file_created_at timestamptz default now())
  returns uuid
  language plpgsql
as $$
declare
  v_id uuid := gen_random_uuid();
  v_event uuid := pg_temp.eid(p_event);
begin
  insert into public.event_photos (
    id, event_id, host_id, sort_order, storage_path, byte_size, width, height,
    thumbnail_path, thumbnail_byte_size, thumbnail_width, thumbnail_height, consent_confirmed_at
  )
  select v_id, e.id, e.host_id, p_sort, e.id || '/' || v_id || '.jpg', 100, 100, 100,
    e.id || '/' || v_id || '_thumb.jpg', 10, 10, 10, now()
  from public.events as e where e.id = v_event;
  insert into storage.objects (bucket_id, name, created_at)
  values ('event-photos', v_event || '/' || v_id || '.jpg', p_file_created_at),
    ('event-photos', v_event || '/' || v_id || '_thumb.jpg', p_file_created_at);
  return v_id;
end;
$$;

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

select pg_temp.signup(i) from generate_series(1, 7) as i;
select pg_temp.signup(8, now() - interval '31 days', false);
select pg_temp.signup(9, now() - interval '29 days', false);
select pg_temp.signup(10, now() - interval '31 days', true);

insert into public.profiles (user_id, nickname, experience_level)
select pg_temp.uid(i), 'ひと' || i, 'beginner' from generate_series(1, 7) as i where i <> 6;

insert into auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
values (gen_random_uuid(), pg_temp.uid(6), 'totp', 'verified', now(), now());
update public.users set role = 'admin' where id = pg_temp.uid(6);
update public.users set status = 'suspended' where id = pg_temp.uid(5);

-- 開催前・終わった募集は、作った後に日時をずらす（作成の関数を通さないため、直接入れる）
select pg_temp.event(1, 1, now() + interval '3 days');
select pg_temp.event(2, 1, now() - interval '3 days');
select pg_temp.event(3, 1, now() + interval '4 days');
select pg_temp.event(4, 4, now() + interval '3 days');
select pg_temp.event(5, 7, now() - interval '3 days');
select pg_temp.event(6, 1, now() - interval '400 days');
select pg_temp.event(7, 1, now() - interval '400 days');
update public.events set hidden_at = now() - interval '366 days' where id = pg_temp.eid(6);
update public.events set hidden_at = now() - interval '364 days' where id = pg_temp.eid(7);

select pg_temp.app(1, 2, 'approved');
select pg_temp.app(2, 2, 'approved');
select pg_temp.app(3, 2, 'pending');

select pg_temp.photo(5, 1);
select pg_temp.photo(5, 2);
select pg_temp.photo(6, 1);
select pg_temp.photo(7, 1);

insert into public.conversations (id, event_id, host_id, inquirer_id, started_by, last_message_at)
values ('cccccccc-0000-4000-8000-000000000001', pg_temp.eid(1), pg_temp.uid(1), pg_temp.uid(2), pg_temp.uid(2), now());
insert into public.messages (conversation_id, sender_id, body, client_request_id)
values ('cccccccc-0000-4000-8000-000000000001', pg_temp.uid(2), 'よろしくお願いします', gen_random_uuid());

insert into public.blocks (blocker_id, blocked_id) values (pg_temp.uid(2), pg_temp.uid(3)), (pg_temp.uid(3), pg_temp.uid(2));
insert into public.notifications (user_id, type, event_id, dedupe_key)
values (pg_temp.uid(2), 'event_cancelled', pg_temp.eid(1), 'test:p');


-- ---------------------------------------------------------------------
-- 退会の画面の事前確認（get_withdrawal_check。docs/13 の8-1 の #1）：本人だけ。withdraw_user と同じ条件で数える
-- ---------------------------------------------------------------------
set local role authenticated;
select pg_temp.as_user(2);
select is(public.get_withdrawal_check(),
  '{"status": "available", "approved_participations": 1, "pending_applications": 1}'::jsonb,
  '参加者：開催前の承認済み1件・承認待ち1件を数え、終わった募集の参加は数えない');
select pg_temp.as_user(1);
select is(public.get_withdrawal_check() ->> 'status', 'hosting_upcoming', '開催前の募集の主催者は退会できない');
select is((select array_agg(x ->> 'id' order by ord) from jsonb_array_elements(public.get_withdrawal_check() -> 'events')
  with ordinality as t(x, ord)), array[pg_temp.eid(1)::text, pg_temp.eid(3)::text],
  '退会を止めている募集は、開催前のものだけを開始の順に返す（終わった・非表示の募集は含めない）');
select pg_temp.as_user(5);
select is(public.get_withdrawal_check(), '{"status": "unavailable", "reason": "suspended"}'::jsonb,
  '利用停止中の人は自分で退会できない（M-06）');
select pg_temp.as_user(6, 'aal2');
select is(public.get_withdrawal_check(), '{"status": "unavailable", "reason": "admin"}'::jsonb,
  '管理者は退会できない');
select set_config('request.jwt.claims', '{"role": "authenticated"}', true);
select throws_ok('select public.get_withdrawal_check()', 'P0001', 'auth_required', '未ログインは確かめられない');
reset role;
set local role anon;
select throws_ok('select public.get_withdrawal_check()', '42501', null, 'anon は呼べない');
reset role;


-- ---------------------------------------------------------------------
-- 権限：本人を含め、利用者・未ログインはサーバー専用の関数を呼べない（本人以外を退会させられない）
-- ---------------------------------------------------------------------
select pg_temp.as_user(3);
set local role authenticated;
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(2)), '42501', null,
  '利用者は、ほかの人の ID を渡して request_withdrawal を呼べない');
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(3)), '42501', null,
  '本人も request_withdrawal を直接呼べない（パスワードの再入力を通らないため）');
select throws_ok(format('select public.finalize_withdrawal(%L)', pg_temp.uid(2)), '42501', null,
  '利用者は finalize_withdrawal を呼べない');
select throws_ok(format('select private.start_withdrawal_by_operator(%L)', pg_temp.uid(2)), '42501', null,
  '利用者は start_withdrawal_by_operator を呼べない');
select throws_ok('select * from public.list_stalled_withdrawals()', '42501', null, '利用者は list_stalled_withdrawals を呼べない');
select throws_ok('select * from public.list_orphan_photo_files()', '42501', null, '利用者は list_orphan_photo_files を呼べない');
select throws_ok('select public.purge_expired()', '42501', null, '利用者は purge_expired を呼べない');
select throws_ok('select public.delete_unverified_users()', '42501', null, '利用者は delete_unverified_users を呼べない');
reset role;

select pg_temp.as_user(6, 'aal2');
set local role authenticated;
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(2)), '42501', null,
  '管理者（aal2）も request_withdrawal を呼べない');
select throws_ok(format('select private.start_withdrawal_by_operator(%L)', pg_temp.uid(2)), '42501', null,
  '管理者も start_withdrawal_by_operator を呼べない');
reset role;

set local role anon;
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(2)), '42501', null,
  '未ログインは request_withdrawal を呼べない');
reset role;

set local role service_role;
select throws_ok(format('select private.start_withdrawal_by_operator(%L)', pg_temp.uid(5)), '42501', null,
  'service_role も start_withdrawal_by_operator を呼べない（運営者の SQL だけ）');
reset role;


-- ---------------------------------------------------------------------
-- 断る場合（service_role で。Edge Function と同じ）
-- ---------------------------------------------------------------------
set local role service_role;
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(4)), 'P0001', 'hosting_upcoming_events',
  '開催前の募集を主催している人は退会できない');
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(5)), 'P0001', 'not_allowed',
  '停止中の人は自分で退会できない（問い合わせで運営者が受け付ける）');
select throws_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(6)), 'P0001', 'not_allowed',
  '管理者は退会できない');
select throws_ok(format('select public.request_withdrawal(%L)', gen_random_uuid()), 'P0001', 'not_allowed',
  'ない人は退会できない');
select throws_ok(format('select public.finalize_withdrawal(%L)', pg_temp.uid(3)), 'P0001', 'invalid_status',
  '段階1の前に退会を終えられない');
reset role;
select is((select status from public.users where id = pg_temp.uid(4)), 'active', '断った主催者の状態は変わらない');
select is((select count(*)::int from public.profiles where user_id = pg_temp.uid(4)), 1, '断った主催者のプロフィールは残る');


-- ---------------------------------------------------------------------
-- 参加者 P の退会
-- ---------------------------------------------------------------------
set local role service_role;
select lives_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(2)), '参加者は退会を始められる');
select lives_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(2)), '退会の再実行は成功とみなす');
reset role;

select is((select status from public.users where id = pg_temp.uid(2)), 'withdrawing', '段階1の後は withdrawing');
select is((select count(*)::int from public.profiles where user_id = pg_temp.uid(2)), 0, 'プロフィールが残らない');
select is((select count(*)::int from private.user_birthdates where user_id = pg_temp.uid(2)), 0, '生年月日が残らない');
select is((select count(*)::int from public.notifications where user_id = pg_temp.uid(2)), 0, '本人の通知が残らない');
select is((select count(*)::int from public.blocks where blocker_id = pg_temp.uid(2)), 0, '本人が設定したブロックは消える');
select is((select count(*)::int from public.blocks where blocker_id = pg_temp.uid(3)), 1, 'ほかの人が設定したブロックは残る');
select is((select status from public.event_participants where event_id = pg_temp.eid(1) and user_id = pg_temp.uid(2)),
  'cancelled', '開催前の承認済みはキャンセル');
select is((select status from public.event_participants where event_id = pg_temp.eid(3) and user_id = pg_temp.uid(2)),
  'retracted', '開催前の承認待ちは取り下げ');
select is((select status from public.event_participants where event_id = pg_temp.eid(2) and user_id = pg_temp.uid(2)),
  'approved', '終わった募集の参加は変えない（記録を残す）');
select is((select count(*)::int from public.notifications
  where user_id = pg_temp.uid(1) and type = 'participation_cancelled' and event_id = pg_temp.eid(1)), 1,
  '承認済みのキャンセルは主催者へ1件通知する');
select is((select count(*)::int from public.notifications where user_id = pg_temp.uid(1) and event_id = pg_temp.eid(3)), 0,
  '承認待ちの取り下げは通知しない');
select is((select count(*)::int from public.messages where sender_id = pg_temp.uid(2)), 1, 'メッセージは残る');

-- 退会した人の会話の相手の見え方
select pg_temp.as_user(1);
set local role authenticated;
select is(
  (select row(partner_nickname, partner_is_withdrawn)::text from public.get_my_conversations()
   where conversation_id = 'cccccccc-0000-4000-8000-000000000001'),
  row(null::text, true)::text,
  '退会した人の会話の相手は、ニックネームなしで「退会した」と見える');
select is((select row(nickname, is_withdrawn)::text from public.get_profiles(array[pg_temp.uid(2)])),
  row(null::text, true)::text, 'プロフィールも「退会した」と見え、ニックネームは返らない');
reset role;

-- 退会の手続き中の人は書き込めない（トークンが残っていても）
select pg_temp.as_user(2);
set local role authenticated;
select throws_ok(format('select public.apply_to_event(%L)', pg_temp.eid(4)), 'P0001', 'not_allowed',
  '退会の手続き中の人は応募できない');
select throws_ok(
  $$select * from public.send_message('cccccccc-0000-4000-8000-000000000001', 'こんにちは', gen_random_uuid())$$,
  'P0001', 'not_allowed', '退会の手続き中の人は送信できない');
reset role;

-- 止まった退会の一覧と、退会を終える
set local role service_role;
select ok(pg_temp.uid(2) in (select user_id from public.list_stalled_withdrawals()), '止まった退会の一覧に出る');
select lives_ok(format('select public.finalize_withdrawal(%L)', pg_temp.uid(2)), '退会を終えられる');
select lives_ok(format('select public.finalize_withdrawal(%L)', pg_temp.uid(2)), '終えた後の再実行は成功とみなす');
select ok(pg_temp.uid(2) not in (select user_id from public.list_stalled_withdrawals()), '終えた退会は一覧から消える');
reset role;
select is((select status from public.users where id = pg_temp.uid(2)), 'withdrawn', '退会を終えると withdrawn');
select is((select count(*)::int from auth.users where id = pg_temp.uid(2)), 0, '認証アカウントが消える');
select is((select count(*)::int from public.users where id = pg_temp.uid(2)), 1,
  '認証アカウントの削除後も users は残る（12-1 の#7）');
select is((select count(*)::int from private.user_agreements where user_id = pg_temp.uid(2)), 3, '同意の記録は残る（期限は退会から1年）');


-- ---------------------------------------------------------------------
-- 終わった募集の主催者 K の退会：住所・写真の記録が消え、写真のファイルを消すまで終えられない
-- ---------------------------------------------------------------------
set local role service_role;
select lives_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(7)), '終わった募集だけの主催者は退会できる');
reset role;
select is((select count(*)::int from public.event_locations where event_id = pg_temp.eid(5)), 0,
  '主催した募集の住所が残らない');
select is((select count(*)::int from public.event_photos where event_id = pg_temp.eid(5)), 0,
  '主催した募集の写真の記録が残らない');
select is((select count(*)::int from public.events where id = pg_temp.eid(5)), 1, '募集の記録は残る');

set local role service_role;
select is((select count(*)::int from public.list_orphan_photo_files(pg_temp.uid(7))), 4,
  '退会した主催者の写真のファイル（2枚の本体と小さい版）を、置いた時刻によらず消す対象にする');
select is((select count(*)::int from public.list_orphan_photo_files(pg_temp.uid(1))), 0,
  '退会していない人を指定しても、ファイルは対象にならない');
select throws_ok(format('select public.finalize_withdrawal(%L)', pg_temp.uid(7)), 'P0001', 'photo_files_remain',
  '写真のファイルが残っている間は、認証アカウントを消さない');
-- 段階2の後に写真が届いた場合（06の8-5）：記録は作れず、届いたファイルも消す対象になる
select throws_like(
  format($f$select * from public.add_event_photo(%L, %L, gen_random_uuid(), 100, 100, 100, 10, 10, 10, true)$f$,
    pg_temp.uid(7), pg_temp.eid(5)),
  '%', '退会の手続きに入った主催者の写真の記録は作れない');
reset role;
insert into storage.objects (bucket_id, name, created_at)
values ('event-photos', pg_temp.eid(5) || '/' || gen_random_uuid() || '.jpg', now());
set local role service_role;
select is((select count(*)::int from public.list_orphan_photo_files(pg_temp.uid(7))), 5,
  '退会の手続きの後に届いたファイルも、置いた時刻によらず消す対象にする');
reset role;

set local storage.allow_delete_query = 'true';
delete from storage.objects where bucket_id = 'event-photos' and name like pg_temp.eid(5) || '/%';
set local role service_role;
select lives_ok(format('select public.finalize_withdrawal(%L)', pg_temp.uid(7)), 'ファイルを消した後は退会を終えられる');
reset role;
select is((select count(*)::int from auth.users where id = pg_temp.uid(7)), 0, '主催者の認証アカウントも消える');


-- ---------------------------------------------------------------------
-- 停止中の人は、運営者が受け付ける（M-06）
-- ---------------------------------------------------------------------
select lives_ok(format('select private.start_withdrawal_by_operator(%L)', pg_temp.uid(5)), '運営者は停止中の人の退会を始められる');
select is((select status from public.users where id = pg_temp.uid(5)), 'withdrawing', '停止中の人も withdrawing になる');
select throws_ok(format('select private.start_withdrawal_by_operator(%L)', pg_temp.uid(4)), 'P0001', 'hosting_upcoming_events',
  '運営者の受付でも、開催前の募集の主催者は断る');


-- ---------------------------------------------------------------------
-- 期限後の削除（purge_expired）：期限前のデータは消えない
-- ---------------------------------------------------------------------
insert into public.notifications (user_id, type, event_id, dedupe_key, created_at) values
  (pg_temp.uid(3), 'event_cancelled', pg_temp.eid(1), 'test:91', now() - interval '91 days'),
  (pg_temp.uid(3), 'event_cancelled', pg_temp.eid(1), 'test:89', now() - interval '89 days');

insert into private.reports (id, reporter_id, subject_user_id, reported_user_id, reason, detail, status, snapshot,
  snapshot_version, handled_at, resolution_note, created_at) values
  ('dddddddd-0000-4000-8000-000000000001', pg_temp.uid(3), pg_temp.uid(1), pg_temp.uid(1), 'other', '補足', 'resolved',
   '{"kind":"user"}', 1, now() - interval '366 days', '記録', now() - interval '400 days'),
  ('dddddddd-0000-4000-8000-000000000002', pg_temp.uid(4), pg_temp.uid(1), pg_temp.uid(1), 'other', '補足', 'dismissed',
   '{"kind":"user"}', 1, now() - interval '364 days', '記録', now() - interval '400 days'),
  ('dddddddd-0000-4000-8000-000000000003', pg_temp.uid(10), pg_temp.uid(1), pg_temp.uid(1), 'other', '補足', 'open',
   '{"kind":"user"}', 1, null, null, now() - interval '800 days');

-- 同意の記録：P は退会から366日、K は364日とする
update public.users set withdrawn_at = now() - interval '366 days' where id = pg_temp.uid(2);
update public.users set withdrawn_at = now() - interval '364 days' where id = pg_temp.uid(7);
select ok((select count(*) from private.user_agreements where user_id = pg_temp.uid(2)) > 0,
  '同意の記録：消す前に、退会から1年を過ぎた人の記録がある');
select set_config('test.agreements',
  (select count(*) from private.user_agreements where user_id = pg_temp.uid(2))::text, true);

set local role service_role;
select is(public.purge_expired(), jsonb_build_object('notifications', 1, 'reports', 1, 'hidden_event_photos', 1,
  'agreements', current_setting('test.agreements')::int), '期限を過ぎたものだけを消す（件数）');
reset role;

select is((select count(*)::int from private.user_agreements where user_id = pg_temp.uid(2)), 0,
  '同意の記録：退会から1年を過ぎた人の記録が消える');
select ok((select count(*) from private.user_agreements where user_id = pg_temp.uid(7)) > 0,
  '同意の記録：退会から364日の人の記録は残る');
select ok((select count(*) from private.user_agreements where user_id = pg_temp.uid(3)) > 0,
  '同意の記録：退会していない人の記録は消えない');

select is((select array_agg(dedupe_key order by dedupe_key) from public.notifications where dedupe_key like 'test:%'),
  array['test:89'], '通知：作成から90日を過ぎたものだけ消え、89日のものは残る');
select is((select row(snapshot, detail, resolution_note, redacted_at is not null)::text from private.reports
  where id = 'dddddddd-0000-4000-8000-000000000001'),
  row(null::jsonb, null::text, null::text, true)::text, '通報：対応の終了から1年を過ぎた控え・補足・対応の記録が消える');
select is((select count(*)::int from private.reports where id = 'dddddddd-0000-4000-8000-000000000001'), 1,
  '通報：行は残る');
select is((select snapshot is not null and detail is not null from private.reports
  where id = 'dddddddd-0000-4000-8000-000000000002'), true, '通報：対応の終了から364日のものは残る');
select is((select snapshot is not null from private.reports where id = 'dddddddd-0000-4000-8000-000000000003'), true,
  '通報：対応が終わっていないものは、古くても消えない');
select is((select count(*)::int from public.event_photos where event_id = pg_temp.eid(6)), 0,
  '非表示から1年を過ぎた募集の写真の記録が消える');
select is((select count(*)::int from public.event_photos where event_id = pg_temp.eid(7)), 1,
  '非表示から364日の募集の写真の記録は残る');

-- 消した写真のファイルは、記録のないファイルとして消す対象になる（置いてから1時間を過ぎたもの）
update storage.objects set created_at = now() - interval '2 hours'
where bucket_id = 'event-photos' and name like pg_temp.eid(6) || '/%';
insert into storage.objects (bucket_id, name, created_at) values
  ('event-photos', pg_temp.eid(1) || '/' || gen_random_uuid() || '.jpg', now() - interval '10 minutes');
set local role service_role;
select is((select count(*)::int from public.list_orphan_photo_files() as f where f like pg_temp.eid(6) || '/%'), 2,
  '記録を消した写真のファイル（1時間を過ぎた）は消す対象になる');
select is((select count(*)::int from public.list_orphan_photo_files() as f where f like pg_temp.eid(1) || '/%'), 0,
  '置いて1時間以内の記録のないファイル（Edge Function の処理中）は消さない');
select is((select count(*)::int from public.list_orphan_photo_files() as f where f like pg_temp.eid(7) || '/%'), 0,
  '記録のあるファイルは消さない');
reset role;

-- 消した通報は戻せない。消す以外で控え・補足を変えられない
select throws_ok($$update private.reports set redacted_at = null where id = 'dddddddd-0000-4000-8000-000000000001'$$,
  'P0001', 'immutable_column', '消した通報を戻せない');
select throws_ok($$update private.reports set detail = '書き換え' where id = 'dddddddd-0000-4000-8000-000000000002'$$,
  'P0001', 'immutable_column', '消す以外で補足を書き換えられない');
select throws_ok($$update private.reports set snapshot = null, redacted_at = now()
  where id = 'dddddddd-0000-4000-8000-000000000003'$$,
  '23514', null, '対応が終わっていない通報は消せない（CHECK）');


-- ---------------------------------------------------------------------
-- 未認証のアカウントの削除（30日）
-- ---------------------------------------------------------------------
set local role service_role;
select is(public.delete_unverified_users(), '{"deleted": 1, "skipped": 0}'::jsonb, '未認証で30日を過ぎた1件だけを消す');
reset role;
select is((select count(*)::int from auth.users where id = pg_temp.uid(8)), 0, '未認証（31日）の認証アカウントが消える');
select is((select count(*)::int from public.users where id = pg_temp.uid(8)), 0, '未認証（31日）の users が消える');
select is((select count(*)::int from private.user_birthdates where user_id = pg_temp.uid(8)), 0, '未認証（31日）の生年月日が消える');
select is((select count(*)::int from private.user_agreements where user_id = pg_temp.uid(8)), 0, '未認証（31日）の同意の記録が消える');
select is((select count(*)::int from auth.users where id in (pg_temp.uid(9), pg_temp.uid(10))), 2,
  '未認証（29日）と認証済み（31日）は消えない');


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩くすると、上の「呼べない」「断る」の試験が失敗する状態になる
-- ---------------------------------------------------------------------
grant execute on function private.request_withdrawal(uuid) to authenticated;
grant execute on function public.request_withdrawal(uuid) to authenticated;
select pg_temp.as_user(3);
set local role authenticated;
select lives_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(10)),
  '緩い権限があると、利用者がほかの人を退会させられる（試験が誤りを見つけられる）');
reset role;

create or replace function private.withdraw_user(p_user_id uuid, p_by_operator boolean)
  returns void
  language sql
  security definer
  set search_path = ''
as $$
  update public.users set status = 'withdrawing', withdrawal_requested_at = now() where id = p_user_id;
$$;
set local role service_role;
select lives_ok(format('select public.request_withdrawal(%L)', pg_temp.uid(4)),
  '主催者の確かめを外すと、開催前の募集の主催者が退会できる（試験が誤りを見つけられる）');
reset role;
select is((select count(*)::int from public.profiles where user_id = pg_temp.uid(4)), 1,
  '削除を外すと、プロフィールが残る（試験が誤りを見つけられる）');

select * from finish();

rollback;
