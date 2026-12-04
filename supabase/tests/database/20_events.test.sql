-- 募集（events・event_locations・event_photos）の RLS・権限・関数の試験（docs/13 の3-2・3-3、PR 3）
-- 必ず試すこと：
--   住所は主催者が読める（承認された人の分は 30_applications.test.sql）／非表示・削除した募集は一覧に出ない／
--   他人の募集を変更・中止できない／作成の回数の上限／開催日時の決まり（未来・1年以内・24時間以内）／
--   未ログインでも公開の項目だけ読める／他人の写真を消せない・見られない募集の写真を読めない／
--   試験が誤りを見つけられる（わざと緩いポリシーを加えると、同じ問い合わせが他人の住所を返す）
-- Storage の API を通した確認（期限付きURL・一覧・アップロードの禁止）は supabase/tests/storage/ で行う
begin;

create extension if not exists pgtap with schema extensions;

-- 今の時刻を、このトランザクションの初め（now()）に固定する。関数の private.clock_now() がこれを返す（docs/13 の3-4）
select set_config('test.now', now()::text, true);
-- 試験の部品（pg_temp の関数）を利用者のロールからも呼べるよう、このトランザクションの間だけ既定の権限を戻す（02_grants.sql）
alter default privileges for role postgres grant execute on functions to public;

select no_plan();

-- ---------------------------------------------------------------------
-- 準備（postgres で作る。取り消しで消える）
-- H：主催者、O：ほかの主催者、P：H の募集に申請した人、N：プロフィールなし、S：停止中、
-- Q：作成の入力の試験、R：回数の試験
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

-- 試験の中の時刻はトランザクションの開始時刻（now()）を基準にする
create function pg_temp.event(
  p_id uuid, p_host uuid, p_starts_at timestamptz,
  p_municipality text default 'nagoya', p_ward text default 'naka', p_capacity integer default 2
)
  returns void
  language plpgsql
as $$
begin
  insert into public.events (
    id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id
  )
  values (
    p_id, p_host, 'バレー ' || left(p_id::text, 8), p_starts_at, p_starts_at + interval '2 hours',
    p_municipality, p_ward, array['beginner'], p_capacity, 500, gen_random_uuid()
  );
  insert into public.event_locations (event_id, venue_name, address)
  values (p_id, '体育館', '名古屋市中区 1-2-3 ' || left(p_id::text, 8));
end;
$$;

create function pg_temp.photo(p_id uuid, p_event uuid, p_host uuid, p_sort smallint)
  returns void
  language sql
as $$
  insert into public.event_photos (
    id, event_id, host_id, sort_order, storage_path, byte_size, width, height,
    thumbnail_path, thumbnail_byte_size, thumbnail_width, thumbnail_height, consent_confirmed_at
  )
  values (
    p_id, p_event, p_host, p_sort, p_event::text || '/' || p_id::text || '.jpg', 1000, 1600, 1200,
    p_event::text || '/' || p_id::text || '_thumb.jpg', 100, 320, 240, now()
  );
$$;

do $$
begin
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000001');
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000002');
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000003');
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000004');
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000005');
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000006');
  perform pg_temp.signup('aaaaaaaa-0000-4000-8000-000000000007');
end
$$;

insert into public.profiles (user_id, nickname, experience_level) values
  ('aaaaaaaa-0000-4000-8000-000000000001', 'ほすと', 'experienced'),
  ('aaaaaaaa-0000-4000-8000-000000000002', 'おーさん', 'beginner'),
  ('aaaaaaaa-0000-4000-8000-000000000003', 'ぴー', 'beginner'),
  ('aaaaaaaa-0000-4000-8000-000000000005', 'えす', 'beginner'),
  ('aaaaaaaa-0000-4000-8000-000000000006', 'きゅー', 'beginner'),
  ('aaaaaaaa-0000-4000-8000-000000000007', 'あーる', 'beginner');
update public.users set status = 'suspended' where id = 'aaaaaaaa-0000-4000-8000-000000000005';

-- e01：受付中、e02：満員（P が承認済み）、e03：中止（P が申請中）、e04：終了（P が取り下げ）、
-- e05：管理者が非表示（P が申請中）、e06：終了して主催者が一覧から削除、e07：O の募集（豊田市）、e08：開催中
do $$
begin
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '2 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '3 days', p_capacity => 1);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '4 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '2 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000005', 'aaaaaaaa-0000-4000-8000-000000000001', now() + interval '5 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000006', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '3 days');
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000007', 'aaaaaaaa-0000-4000-8000-000000000002', now() + interval '6 days', 'toyota', null);
  perform pg_temp.event('eeeeeeee-0000-4000-8000-000000000008', 'aaaaaaaa-0000-4000-8000-000000000001', now() - interval '1 hour');
end
$$;
update public.events set status = 'cancelled', cancelled_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000003';
update public.events set hidden_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000005';
update public.events set hidden_by_host_at = now() where id = 'eeeeeeee-0000-4000-8000-000000000006';

-- 申請は pending でしか作れない（30_applications.sql のトリガー）ため、作ってから状態を変える
insert into public.event_participants (event_id, host_id, user_id, attempt_no, status) values
  ('eeeeeeee-0000-4000-8000-000000000002', 'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000003', 1, 'pending'),
  ('eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000003', 1, 'pending'),
  ('eeeeeeee-0000-4000-8000-000000000004', 'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000003', 1, 'pending'),
  ('eeeeeeee-0000-4000-8000-000000000005', 'aaaaaaaa-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000003', 1, 'pending');
update public.event_participants set status = 'approved', decided_at = now()
where event_id = 'eeeeeeee-0000-4000-8000-000000000002';
update public.event_participants set status = 'retracted', retracted_at = now()
where event_id = 'eeeeeeee-0000-4000-8000-000000000004';

select pg_temp.photo('ffffffff-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', 1::smallint);
select pg_temp.photo('ffffffff-0000-4000-8000-000000000003', 'eeeeeeee-0000-4000-8000-000000000003', 'aaaaaaaa-0000-4000-8000-000000000001', 1::smallint);
select pg_temp.photo('ffffffff-0000-4000-8000-000000000005', 'eeeeeeee-0000-4000-8000-000000000005', 'aaaaaaaa-0000-4000-8000-000000000001', 1::smallint);

-- ページ分けの試験用：瀬戸市に12件（3件は同じ開催日時。ID の順で並ぶ）
do $$
declare
  i integer;
begin
  for i in 1..12 loop
    perform pg_temp.event(
      ('dddddddd-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid,
      'aaaaaaaa-0000-4000-8000-000000000002',
      now() + interval '10 days' + make_interval(hours => least(i, 10)),
      'seto', null
    );
  end loop;
end
$$;

-- 日付の境目の試験用：犬山市に、日本時間の「今日から20日後」の0:00 ちょうどに始まる募集
select pg_temp.event(
  'cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000002',
  (((now() at time zone 'Asia/Tokyo')::date + 20)::timestamp at time zone 'Asia/Tokyo'), 'inuyama', null
);

-- O の分は直接作ったため、回数の試験には使わない


-- ---------------------------------------------------------------------
-- 権限（06の6-1）。関数の EXECUTE の一覧は 11_auth_profiles.test.sql で全体を確かめる
-- ---------------------------------------------------------------------
select ok(
  not has_table_privilege('anon', 'public.events', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('anon', 'public.event_locations', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('anon', 'public.event_photos', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  '未ログインには、募集の表の権限がない'
);
select ok(
  has_column_privilege('authenticated', 'public.events', 'title', 'SELECT')
  and not has_column_privilege('authenticated', 'public.events', 'client_request_id', 'SELECT')
  and not has_table_privilege('authenticated', 'public.events', 'INSERT,UPDATE,DELETE,TRUNCATE')
  and has_table_privilege('authenticated', 'public.event_locations', 'SELECT')
  and not has_table_privilege('authenticated', 'public.event_locations', 'INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('authenticated', 'public.event_photos', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  'ログイン済みは events（client_request_id を除く）・event_locations の SELECT だけ。event_photos は権限なし'
);
select ok(
  not has_table_privilege('service_role', 'public.events', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.event_locations', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', 'public.event_photos', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'),
  'service_role には、募集の表の権限がない'
);
select is_empty(
  $$select a.name from pg_proc as p
    cross join lateral unnest(p.proargnames) as a (name)
    where p.oid in ('public.list_events(date, date, text, text, text, integer, integer)'::regprocedure,
                    'public.get_event(uuid)'::regprocedure,
                    'public.get_my_events(integer, integer)'::regprocedure)
      and a.name in ('address', 'venue_name', 'note', 'host_id', 'client_request_id', 'sport', 'user_id')$$,
  'list_events・get_event・get_my_events は、住所・主催者のID・client_request_id・sport を返さない'
);

-- Storage（06の7-1）：event-photos には閲覧のポリシーだけ。追加・上書き・削除のポリシーはない
select results_eq(
  $$select policyname::text collate "default", cmd::text collate "default", roles::text collate "default"
    from pg_policies where schemaname = 'storage' and tablename = 'objects' order by 1$$,
  $$values ('event_photos_select_viewable'::text, 'SELECT'::text, '{anon,authenticated}'::text)$$,
  'storage.objects のポリシーは、写真の閲覧（anon・authenticated の SELECT）だけ'
);


-- ---------------------------------------------------------------------
-- 未ログイン（anon）：公開の項目だけ。表は読めない
-- ---------------------------------------------------------------------
set local role anon;

select throws_ok($$select * from public.events$$, '42501', null, '未ログインは events を直接読めない');
select throws_ok($$select * from public.event_locations$$, '42501', null, '未ログインは住所を読めない');
select throws_ok($$select * from public.event_photos$$, '42501', null, '未ログインは event_photos を読めない');

select set_eq(
  $$select id from public.list_events(p_municipality => 'nagoya')$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000001'::uuid), ('eeeeeeee-0000-4000-8000-000000000002')$$,
  '一覧は開催前の募集だけ（中止・終了・非表示・主催者が削除・開催中は出ない）'
);
select results_eq(
  $$select title, state, remaining, host_nickname, thumbnail_path from public.list_events(p_municipality => 'nagoya')$$,
  $$values
    ('バレー eeeeeeee'::text, 'open'::text, 2, 'ほすと'::text,
     'eeeeeeee-0000-4000-8000-000000000001/ffffffff-0000-4000-8000-000000000001_thumb.jpg'::text),
    ('バレー eeeeeeee', 'full', 0, 'ほすと', null)$$,
  '一覧は開催日時の順で、状態・残り枠・主催者のニックネーム・1枚目の小さい版を返す'
);
select results_eq(
  $$select title, state, is_host, my_application_status, approved_count, pending_count, jsonb_array_length(photos)
    from public.get_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  $$values ('バレー eeeeeeee'::text, 'open'::text, false, null::text, null::bigint, null::bigint, 1)$$,
  '未ログインも開催前の募集の詳細を読める。人数・申請は返らない'
);
select is(
  (select state from public.get_event('eeeeeeee-0000-4000-8000-000000000008')), 'ongoing',
  '開催中の募集の詳細は、未ログインも読める'
);
select is_empty(
  $$select 1 from public.get_event('eeeeeeee-0000-4000-8000-000000000003')
    union all select 1 from public.get_event('eeeeeeee-0000-4000-8000-000000000004')
    union all select 1 from public.get_event('eeeeeeee-0000-4000-8000-000000000005')
    union all select 1 from public.get_event('99999999-0000-4000-8000-000000000000')$$,
  '中止・終了・非表示・ない募集は、未ログインには返らない（ない場合と同じ）'
);
select ok(
  private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000001/ffffffff-0000-4000-8000-000000000001.jpg')
  and private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000001/ffffffff-0000-4000-8000-000000000001_thumb.jpg'),
  '未ログインも、開催前の募集の写真（本体・小さい版）を見られる'
);
select ok(
  not private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000003/ffffffff-0000-4000-8000-000000000003.jpg')
  and not private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000005/ffffffff-0000-4000-8000-000000000005.jpg')
  and not private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000001/ffffffff-0000-4000-8000-000000000099.jpg')
  and not private.can_view_event_photo('not-a-uuid/x.jpg'),
  '未ログインは、中止・非表示の募集の写真と、記録にない置き場所を見られない'
);
select throws_ok(
  $$select public.create_event(gen_random_uuid(), 'x', now() + interval '1 day', now() + interval '25 hours',
    'nagoya', 'naka', array['beginner'], null, null, null, 1, 0, null, null, '住所', null)$$,
  '42501', null, '未ログインは募集を作れない'
);
select throws_ok($$select public.get_my_events()$$, '42501', null, '未ログインは get_my_events を使えない');

reset role;


-- ---------------------------------------------------------------------
-- ページ分けと絞り込み（未ログイン）
-- ---------------------------------------------------------------------
set local role anon;

select results_eq(
  $$select count(distinct id), count(*), min(total_count), max(total_count) from (
      select * from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 0)
      union all select * from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 5)
      union all select * from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 10)
    ) as pages$$,
  $$values (12::bigint, 12::bigint, 12::bigint, 12::bigint)$$,
  '5件ずつ3ページで、12件を重複も抜けもなく返し、総数はどのページでも12'
);
select results_eq(
  $$select array_agg(id order by n) from (
      select id, row_number() over () as n from (
        select * from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 0)
        union all select * from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 5)
        union all select * from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 10)
      ) as pages
    ) as numbered$$,
  $$select array_agg(id order by starts_at, id) from public.list_events(p_municipality => 'seto', p_limit => 50)$$,
  'ページをつなげると、開催日時・ID の順（同じ日時は ID の順）になる'
);
select is_empty(
  $$select 1 from public.list_events(p_municipality => 'seto', p_limit => 5, p_offset => 12)$$,
  '総数を超える位置は、行を返さない'
);
select is((select count(*) from public.list_events()), 10::bigint, '件数の初期値は10');
select throws_ok($$select * from public.list_events(p_limit => 51)$$, 'P0001', 'invalid_paging', '件数は50まで');
select throws_ok($$select * from public.list_events(p_limit => 0)$$, 'P0001', 'invalid_paging', '件数は1以上');
select throws_ok($$select * from public.list_events(p_offset => -1)$$, 'P0001', 'invalid_paging', '位置は0以上');
select throws_ok(
  $$select * from public.list_events(p_municipality => 'toyota', p_ward => 'naka')$$,
  'P0001', 'invalid_filter', '名古屋市以外の市町村に区を付けた絞り込みは断る'
);
select throws_ok(
  $$select * from public.list_events(p_ward => 'naka')$$,
  'P0001', 'invalid_filter', '市町村なしの区の絞り込みは断る'
);
select throws_ok(
  $$select * from public.list_events(p_availability => 'closed')$$,
  'P0001', 'invalid_filter', '受付の状態は open・full だけ'
);
select set_eq(
  $$select id from public.list_events(p_availability => 'full', p_limit => 50)$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000002'::uuid)$$,
  '満員の絞り込みは、満員の募集だけ'
);
select is(
  (select count(*) from public.list_events(p_municipality => 'nagoya', p_availability => 'open')),
  1::bigint,
  '受付中の絞り込みは、満員を除く'
);
select set_eq(
  $$select id from public.list_events(p_date_from => (now() at time zone 'Asia/Tokyo')::date + 20, p_date_to => (now() at time zone 'Asia/Tokyo')::date + 20)$$,
  $$values ('cccccccc-0000-4000-8000-000000000001'::uuid)$$,
  '日付の絞り込みは日本時間の開催日で数え、0:00 ちょうどの募集はその日に入る'
);
select is_empty(
  $$select 1 from public.list_events(p_municipality => 'inuyama', p_date_to => (now() at time zone 'Asia/Tokyo')::date + 19)$$,
  '前の日までの絞り込みには入らない'
);
select set_eq(
  $$select id from public.list_events(p_municipality => 'toyota')$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000007'::uuid)$$,
  '市町村の絞り込み'
);

reset role;


-- ---------------------------------------------------------------------
-- O（ほかの利用者）：H の住所を読めない。H の募集を変更・中止できない
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select set_eq(
  $$select event_id from public.event_locations$$,
  $$select id from (values ('eeeeeeee-0000-4000-8000-000000000007'::uuid), ('cccccccc-0000-4000-8000-000000000001'::uuid)) as v (id)
    union select ('dddddddd-0000-4000-8000-0000000000' || lpad(i::text, 2, '0'))::uuid from generate_series(1, 12) as i$$,
  '住所は自分の募集の分だけ読める（他人の募集の住所は読めない）'
);
select is_empty(
  $$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  '他人の受付中の募集の住所は読めない'
);
select set_eq(
  $$select id from public.events where host_id = 'aaaaaaaa-0000-4000-8000-000000000001'$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000001'::uuid), ('eeeeeeee-0000-4000-8000-000000000002'),
           ('eeeeeeee-0000-4000-8000-000000000008')$$,
  '他人の募集は、開催前・開催中だけ表から読める（中止・終了・非表示は読めない）'
);
select is_empty(
  $$select 1 from public.get_event('eeeeeeee-0000-4000-8000-000000000003')
    union all select 1 from public.get_event('eeeeeeee-0000-4000-8000-000000000005')$$,
  '申請していない中止・非表示の募集は、get_event でも返らない'
);
select throws_ok($$select public.cancel_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'event_not_found', '他人の募集を中止できない');
select throws_ok($$select public.hide_my_event('eeeeeeee-0000-4000-8000-000000000004')$$,
  'P0001', 'event_not_found', '他人の終わった募集を一覧から削除できない');
-- 利用者は add_event_photo を直接呼べない（サーバー専用。Edge Function だけが service_role で呼ぶ）
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000002', 'eeeeeeee-0000-4000-8000-000000000007',
    gen_random_uuid(), 1000, 100, 100, 100, 10, 10, true)$$,
  '42501', null, '利用者は add_event_photo（入口）を直接呼べない'
);
select throws_ok(
  $$select * from private.add_event_photo('aaaaaaaa-0000-4000-8000-000000000002', 'eeeeeeee-0000-4000-8000-000000000007',
    gen_random_uuid(), 1000, 100, 100, 100, 10, 10, true)$$,
  '42501', null, '利用者は add_event_photo（本体）を直接呼べない'
);
set local role service_role;
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000002', 'eeeeeeee-0000-4000-8000-000000000001',
    gen_random_uuid(), 1000, 100, 100, 100, 10, 10, true)$$,
  'P0001', 'event_not_found', '他人の募集に写真を載せられない（Edge Function が JWT から求めた操作者で判定する）'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000005', 'eeeeeeee-0000-4000-8000-000000000005',
    gen_random_uuid(), 1000, 100, 100, 100, 10, 10, true)$$,
  'P0001', 'not_allowed', '停止中の人は写真を載せられない'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-0000000000ff', 'eeeeeeee-0000-4000-8000-000000000001',
    gen_random_uuid(), 1000, 100, 100, 100, 10, 10, true)$$,
  'P0001', 'not_allowed', '存在しない操作者では写真を載せられない'
);
select throws_ok(
  $$select * from public.add_event_photo(null, 'eeeeeeee-0000-4000-8000-000000000001',
    gen_random_uuid(), 1000, 100, 100, 100, 10, 10, true)$$,
  'P0001', 'auth_required', '操作者なしでは写真を載せられない'
);
set local role authenticated;
select throws_ok($$update public.events set title = '乗っ取り' where id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  '42501', null, '他人の募集を直接書き換えられない');
select throws_ok($$delete from public.events where id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  '42501', null, '募集を直接消せない');
select throws_ok($$update public.event_locations set address = '別の住所'$$,
  '42501', null, '住所を直接書き換えられない');
select throws_ok($$delete from public.event_photos$$, '42501', null, '写真の記録を直接消せない');
select throws_ok(
  $$insert into public.events (host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee, client_request_id)
    values ('aaaaaaaa-0000-4000-8000-000000000002', 'x', now() + interval '1 day', now() + interval '25 hours',
      'nagoya', 'naka', array['beginner'], 1, 0, gen_random_uuid())$$,
  '42501', null, '募集を直接作れない（回数・日時の検証を通らない）'
);
select ok(
  not private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000003/ffffffff-0000-4000-8000-000000000003.jpg'),
  '申請していない中止の募集の写真は見られない'
);

reset role;


-- ---------------------------------------------------------------------
-- P（H の募集に申請した人）：中止・終了・非表示の見え方。住所は承認された募集だけ（PR 4）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000003", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select results_eq(
  $$select state, is_hidden, my_application_status, my_can_reapply from public.get_event('eeeeeeee-0000-4000-8000-000000000003')$$,
  $$values ('cancelled'::text, false, 'pending'::text, false)$$,
  '申請したことがある人は、中止した募集の詳細と自分の申請を読める'
);
select results_eq(
  $$select state, my_application_status, my_can_reapply from public.get_event('eeeeeeee-0000-4000-8000-000000000004')$$,
  $$values ('ended'::text, 'retracted'::text, true)$$,
  '取り下げた人は、終了した募集の詳細を読め、再申請できるかを返す'
);
select results_eq(
  $$select is_hidden, state, title, municipality, starts_at is not null, jsonb_array_length(photos)
    from public.get_event('eeeeeeee-0000-4000-8000-000000000005')$$,
  $$values (true, 'hidden'::text, null::text, null::text, true, 0)$$,
  '非表示の募集は、申請したことがある人に、非表示であることと開催日時だけを返す'
);
select set_eq(
  $$select id from public.events where host_id = 'aaaaaaaa-0000-4000-8000-000000000001'$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000001'::uuid), ('eeeeeeee-0000-4000-8000-000000000002'),
           ('eeeeeeee-0000-4000-8000-000000000003'), ('eeeeeeee-0000-4000-8000-000000000004'),
           ('eeeeeeee-0000-4000-8000-000000000008')$$,
  '申請したことがある人は、中止・終了の募集も表から読める（非表示・申請していない終了は読めない）'
);
select set_eq($$select event_id from public.event_locations$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000002'::uuid)$$,
  '承認済みの参加者は、その募集の住所だけを読める（申請中・取り下げ・中止・非表示の募集は読めない。詳しくは 30_applications）');
select ok(
  private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000003/ffffffff-0000-4000-8000-000000000003_thumb.jpg')
  and not private.can_view_event_photo('eeeeeeee-0000-4000-8000-000000000005/ffffffff-0000-4000-8000-000000000005.jpg'),
  '申請したことがある人は中止の募集の写真を見られ、非表示の募集の写真は見られない'
);

reset role;


-- ---------------------------------------------------------------------
-- S（停止中）：未ログインと同じ範囲だけ
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000005", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select is_empty($$select 1 from public.events$$, '停止中の人は events を表から読めない');
select is((select count(*) from public.list_events(p_municipality => 'nagoya')), 2::bigint,
  '停止中の人も、一覧は未ログインと同じ範囲で読める');
select throws_ok($$select * from public.get_my_events()$$, 'P0001', 'not_allowed', '停止中の人は get_my_events を使えない');
select throws_ok(
  $$select public.create_event(gen_random_uuid(), 'x', now() + interval '1 day', now() + interval '25 hours',
    'nagoya', 'naka', array['beginner'], null, null, null, 1, 0, null, null, '住所', null)$$,
  'P0001', 'not_allowed', '停止中の人は募集を作れない'
);

reset role;


-- ---------------------------------------------------------------------
-- H（主催者）：住所・一覧・削除・中止・写真
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select set_eq(
  $$select event_id from public.event_locations$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000001'::uuid), ('eeeeeeee-0000-4000-8000-000000000002'),
           ('eeeeeeee-0000-4000-8000-000000000003'), ('eeeeeeee-0000-4000-8000-000000000004'),
           ('eeeeeeee-0000-4000-8000-000000000006'), ('eeeeeeee-0000-4000-8000-000000000008')$$,
  '主催者は自分の募集の住所を、終了・中止の後も読める。非表示の募集の住所は読めない'
);
select results_eq(
  $$select is_host, approved_count, pending_count from public.get_event('eeeeeeee-0000-4000-8000-000000000002')$$,
  $$values (true, 1::bigint, 0::bigint)$$,
  '主催者にだけ、承認済み・承認待ちの人数を返す'
);
select results_eq(
  $$select is_hidden, is_host, title from public.get_event('eeeeeeee-0000-4000-8000-000000000005')$$,
  $$values (true, true, null::text)$$,
  '非表示の募集は、主催者にも開催日時だけ'
);
select set_eq(
  $$select id, is_hidden, title is null from public.get_my_events()$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000001'::uuid, false, false),
           ('eeeeeeee-0000-4000-8000-000000000002', false, false),
           ('eeeeeeee-0000-4000-8000-000000000003', false, false),
           ('eeeeeeee-0000-4000-8000-000000000004', false, false),
           ('eeeeeeee-0000-4000-8000-000000000005', true, true),
           ('eeeeeeee-0000-4000-8000-000000000008', false, false)$$,
  'get_my_events は一覧から削除した募集を返さず、非表示の募集は ID と開催日時だけ'
);
select throws_ok($$select * from public.get_my_events(p_limit => 51)$$, 'P0001', 'invalid_paging', 'get_my_events は50件まで');
select ok(public.has_hosted_events(), '募集したことがある（一覧から削除した募集も数える）');

-- 一覧からの削除（hide_my_event）
select throws_ok($$select public.hide_my_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  'P0001', 'not_hideable', '開催前で非表示でない募集は、一覧から削除できない');
select throws_ok($$select public.hide_my_event('eeeeeeee-0000-4000-8000-000000000008')$$,
  'P0001', 'not_hideable', '開催中の募集は、一覧から削除できない');
select lives_ok($$select public.hide_my_event('eeeeeeee-0000-4000-8000-000000000004')$$, '終了した募集は一覧から削除できる');
select lives_ok($$select public.hide_my_event('eeeeeeee-0000-4000-8000-000000000005')$$, '非表示の募集は一覧から削除できる');
select throws_ok($$select public.hide_my_event('eeeeeeee-0000-4000-8000-000000000004')$$,
  'P0001', 'event_not_found', '削除済みの募集をもう一度削除できない');
select set_eq(
  $$select id from public.get_my_events()$$,
  $$values ('eeeeeeee-0000-4000-8000-000000000001'::uuid), ('eeeeeeee-0000-4000-8000-000000000002'),
           ('eeeeeeee-0000-4000-8000-000000000003'), ('eeeeeeee-0000-4000-8000-000000000008')$$,
  '削除した募集は get_my_events に出ない'
);
select is((select state from public.get_event('eeeeeeee-0000-4000-8000-000000000004')), 'ended',
  '一覧から削除しても、募集の詳細は変わらない');

-- 写真（add_event_photo）。サーバー専用のため service_role で呼ぶ（操作者は H）
set local role service_role;
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', gen_random_uuid(), 1000, 1600, 1200, 100, 320, 240, false)$$,
  'P0001', 'photo_consent_required', '同意の確認なしでは写真を載せられない'
);
select results_eq(
  $$select storage_path = 'eeeeeeee-0000-4000-8000-000000000001/' || photo_id || '.jpg',
           thumbnail_path = 'eeeeeeee-0000-4000-8000-000000000001/' || photo_id || '_thumb.jpg'
    from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', gen_random_uuid(), 1000, 1600, 1200, 100, 320, 240, true)$$,
  $$values (true, true)$$,
  '主催者は開催前の募集に写真を載せられ、置き場所が返る'
);
select lives_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', gen_random_uuid(), 1000, 1200, 1600, 100, 240, 320, true)$$,
  '3枚目も載せられる'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000001', gen_random_uuid(), 1000, 1600, 1200, 100, 320, 240, true)$$,
  'P0001', 'photo_limit', '4枚目は断る'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000002', gen_random_uuid(), 1000, 2000, 1200, 100, 320, 240, true)$$,
  'P0001', 'invalid_photo', '長い辺が1600px を超える写真は断る'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000008', gen_random_uuid(), 1000, 1600, 1200, 100, 320, 240, true)$$,
  'P0001', 'photo_not_allowed', '開催開始後の募集には写真を載せられない'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000003', gen_random_uuid(), 1000, 1600, 1200, 100, 320, 240, true)$$,
  'P0001', 'photo_not_allowed', '中止した募集には写真を載せられない'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000005', gen_random_uuid(), 1000, 1600, 1200, 100, 320, 240, true)$$,
  'P0001', 'event_not_found', '非表示の募集には写真を載せられない'
);
set local role authenticated;
select results_eq(
  $$select jsonb_array_length(photos), photos -> 0 ->> 'id', (photos -> 2 ->> 'width')::integer
    from public.get_event('eeeeeeee-0000-4000-8000-000000000001')$$,
  $$values (3, 'ffffffff-0000-4000-8000-000000000001'::text, 1200)$$,
  'get_event は写真を3枚、並び順で返す'
);
set local role service_role;
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000002', 'ffffffff-0000-4000-8000-000000000001', 1000, 1600, 1200, 100, 320, 240, true)$$,
  'P0001', 'invalid_photo', '使われている写真の ID では載せられない'
);
select throws_ok(
  $$select * from public.add_event_photo('aaaaaaaa-0000-4000-8000-000000000001', 'eeeeeeee-0000-4000-8000-000000000002', null, 1000, 1600, 1200, 100, 320, 240, true)$$,
  'P0001', 'invalid_photo', '写真の ID なしでは載せられない'
);
set local role authenticated;

-- 中止（cancel_event）
select throws_ok($$select public.cancel_event('eeeeeeee-0000-4000-8000-000000000008')$$,
  'P0001', 'not_cancellable', '開催中の募集は中止できない');
select throws_ok($$select public.cancel_event('eeeeeeee-0000-4000-8000-000000000003')$$,
  'P0001', 'not_cancellable', '中止した募集をもう一度中止できない');
select throws_ok($$select public.cancel_event('eeeeeeee-0000-4000-8000-000000000005')$$,
  'P0001', 'event_not_found', '非表示の募集は中止できない');
select lives_ok($$select public.cancel_event('eeeeeeee-0000-4000-8000-000000000001')$$, '開催前の自分の募集は中止できる');
select is((select state from public.get_event('eeeeeeee-0000-4000-8000-000000000001')), 'cancelled', '中止した募集の状態');

reset role;

select is_empty(
  $$select 1 from public.list_events(p_municipality => 'nagoya') where id = 'eeeeeeee-0000-4000-8000-000000000001'$$,
  '中止した募集は一覧に出ない'
);
select is(
  (select count(*) from public.event_participants where event_id = 'eeeeeeee-0000-4000-8000-000000000003'),
  1::bigint,
  '中止しても申請の行・状態は変えない'
);


-- ---------------------------------------------------------------------
-- 作成（create_event）：入力・開催日時の決まり・二重送信（Q）
-- ---------------------------------------------------------------------
create function pg_temp.create_sql(
  p_starts text, p_ends text,
  p_municipality text default 'nagoya', p_ward text default 'naka',
  p_title text default '土曜のバレー', p_website text default null, p_client text default null
)
  returns text
  language sql
as $$
  select format(
    'select public.create_event(%s, %L, %s, %s, %L, %L, array[''beginner''], ''mixed'', ''説明'', ''シューズ'', 6, 500, %L, ''体育館'', ''名古屋市中区 1-1'', null)',
    coalesce(quote_literal(p_client) || '::uuid', 'gen_random_uuid()'), p_title, p_starts, p_ends,
    p_municipality, p_ward, p_website
  );
$$;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000006", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select throws_ok(pg_temp.create_sql($$now() - interval '1 minute'$$, $$now() + interval '1 hour'$$),
  'P0001', 'event_in_past', '開始が過去の募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 year 1 day'$$, $$now() + interval '1 year 1 day 2 hours'$$),
  'P0001', 'event_too_far', '開始が1年より先の募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '2 days 1 minute'$$),
  'P0001', 'invalid_event', '開催時間が24時間を超える募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day'$$),
  'P0001', 'invalid_event', '終了が開始より後でない募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, 'toyota', 'naka'),
  'P0001', 'invalid_event', '名古屋市以外に区を付けた募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, 'nagoya', null),
  'P0001', 'invalid_event', '名古屋市で区のない募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, 'osaka', null),
  'P0001', 'invalid_event', '愛知県の市町村でない募集は作れない');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, p_title => chr(12288) || chr(8203)),
  'P0001', 'invalid_event', '空白・ゼロ幅文字だけのタイトルは断る');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, p_website => 'http://example.com'),
  'P0001', 'invalid_event', 'website_url：http は断る');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, p_website => 'https://user@example.com'),
  'P0001', 'invalid_event', 'website_url：@ を含むホスト部は断る');
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, p_website => 'https://localhost/'),
  'P0001', 'invalid_event', 'website_url：「.」のないホストは断る');
select is(
  (select count(*) from public.events where host_id = 'aaaaaaaa-0000-4000-8000-000000000006'),
  0::bigint,
  '断った作成は、行を残さない'
);

-- 境目：開始が1年後の少し前・開催時間がちょうど24時間は作れる
select lives_ok(pg_temp.create_sql($$now() + interval '1 year' - interval '1 minute'$$, $$now() + interval '1 year 23 hours 59 minutes'$$),
  '開始が1年以内で、開催時間がちょうど24時間の募集は作れる');
select lives_ok(
  pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$,
    p_website => 'https://example.com/circle?id=1', p_client => '0c0c0c0c-0000-4000-8000-000000000001'),
  'https の website_url の募集は作れる'
);
select is(
  (select sport from public.events where host_id = 'aaaaaaaa-0000-4000-8000-000000000006' limit 1),
  'volleyball',
  '競技は volleyball に固定される'
);
select is(
  (select address from public.event_locations as l join public.events as e on e.id = l.event_id
   where e.website_url = 'https://example.com/circle?id=1'),
  '名古屋市中区 1-1',
  '住所も同じ処理で作られ、主催者は読める'
);
select is(
  public.create_event('0c0c0c0c-0000-4000-8000-000000000001', '別のタイトル', now() + interval '3 days',
    now() + interval '3 days 2 hours', 'nagoya', 'naka', array['beginner'], null, null, null, 1, 0, null, null, '住所', null),
  (select id from public.events where website_url = 'https://example.com/circle?id=1'),
  '同じ client_request_id の作成は、新しく作らずに最初の募集のIDを返す（二重送信）'
);
select is(
  (select count(*) from public.events where host_id = 'aaaaaaaa-0000-4000-8000-000000000006'),
  2::bigint,
  '二重送信は1件にまとまる'
);

reset role;

-- N（プロフィールなし）は作れない
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000004", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select throws_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$),
  'P0001', 'profile_required', 'プロフィールのない人は募集を作れない');
select ok(not public.has_hosted_events(), '募集したことがない人は false');
reset role;


-- ---------------------------------------------------------------------
-- 作成の回数（R）：直近24時間に5件まで。二重送信・中止では減らない（14-2）
-- ---------------------------------------------------------------------
set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000007", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;

select lives_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, p_client => '0d0d0d0d-0000-4000-8000-000000000001'), '1件目');
select lives_ok(pg_temp.create_sql($$now() + interval '2 days'$$, $$now() + interval '2 days 2 hours'$$), '2件目');
select lives_ok(pg_temp.create_sql($$now() + interval '3 days'$$, $$now() + interval '3 days 2 hours'$$), '3件目');
select lives_ok(pg_temp.create_sql($$now() + interval '4 days'$$, $$now() + interval '4 days 2 hours'$$), '4件目');
select lives_ok(pg_temp.create_sql($$now() + interval '5 days'$$, $$now() + interval '5 days 2 hours'$$), '5件目');
select lives_ok(pg_temp.create_sql($$now() + interval '1 day'$$, $$now() + interval '1 day 2 hours'$$, p_client => '0d0d0d0d-0000-4000-8000-000000000001'),
  '上限に達していても、同じ client_request_id の再送は最初の募集を返す');
select throws_ok(pg_temp.create_sql($$now() + interval '6 days'$$, $$now() + interval '6 days 2 hours'$$),
  'P0001', 'rate_limited', '6件目は断る');
select lives_ok(
  $$select public.cancel_event((select id from public.events where host_id = 'aaaaaaaa-0000-4000-8000-000000000007' order by starts_at limit 1))$$,
  '1件を中止する'
);
select throws_ok(pg_temp.create_sql($$now() + interval '6 days'$$, $$now() + interval '6 days 2 hours'$$),
  'P0001', 'rate_limited', '中止しても回数は減らない');

reset role;

-- 24時間が過ぎた扱いにする（作成の日時を戻す）と、また作れる。作成の日時は変えられない列のため、
-- このトランザクションの中だけトリガーを止める（取り消しで元に戻る）
alter table public.events disable trigger events_immutable;
update public.events set created_at = now() - interval '24 hours 1 minute'
  where host_id = 'aaaaaaaa-0000-4000-8000-000000000007';
alter table public.events enable trigger events_immutable;

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000007", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select lives_ok(pg_temp.create_sql($$now() + interval '6 days'$$, $$now() + interval '6 days 2 hours'$$),
  '直近24時間の作成が上限より少なければ作れる');
reset role;


-- ---------------------------------------------------------------------
-- トリガー（postgres で直接変えても、決めていない変化を断る）
-- ---------------------------------------------------------------------
select throws_ok(
  $$update public.events set status = 'open', cancelled_at = null where id = 'eeeeeeee-0000-4000-8000-000000000003'$$,
  'P0001', 'invalid_status_change', '中止を取り消せない'
);
select throws_ok(
  $$update public.events set hidden_at = null where id = 'eeeeeeee-0000-4000-8000-000000000005'$$,
  'P0001', 'invalid_status_change', '非表示を戻せない'
);
select throws_ok(
  $$update public.events set hidden_by_host_at = null where id = 'eeeeeeee-0000-4000-8000-000000000006'$$,
  'P0001', 'invalid_status_change', '一覧からの削除を戻せない'
);
select throws_ok(
  $$update public.events set host_id = 'aaaaaaaa-0000-4000-8000-000000000002' where id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  'P0001', 'immutable_column', '主催者を変えられない'
);
select throws_ok(
  $$update public.events set sport = 'volleyball', client_request_id = gen_random_uuid() where id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  'P0001', 'immutable_column', 'client_request_id を変えられない'
);
select throws_ok(
  $$update public.event_photos set sort_order = 2 where id = 'ffffffff-0000-4000-8000-000000000003'$$,
  'P0001', 'update_not_allowed', '写真の記録は変えられない'
);


-- ---------------------------------------------------------------------
-- 試験が誤りを見つけられるか（docs/13 の3-2 の5）
-- わざと緩いポリシーを加えると、O が H の住所を読めてしまう（上の「読めない」の試験が失敗する状態）
-- ---------------------------------------------------------------------
create policy zz_loose_event_locations on public.event_locations for select to authenticated using (true);

set local request.jwt.claims to '{"sub": "aaaaaaaa-0000-4000-8000-000000000002", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select isnt_empty(
  $$select 1 from public.event_locations where event_id = 'eeeeeeee-0000-4000-8000-000000000002'$$,
  '緩いポリシーがあると、他人の住所が読める（試験が誤りを見つけられる）'
);
reset role;

select * from finish();

rollback;
