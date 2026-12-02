-- 登録時のトリガー（handle_new_user）と年代の計算の試験（docs/13 の3-3、PR 2）
-- 必ず試すこと：20歳未満は登録できない／年代が誕生日で変わる
-- 1つのトランザクションで動かし、最後に取り消す（docs/13 の3-1）
begin;

create extension if not exists pgtap with schema extensions;

select no_plan();

-- ---------------------------------------------------------------------
-- 補助（postgres のまま使う。取り消しで消える）
-- ---------------------------------------------------------------------
create function pg_temp.agreements()
  returns jsonb
  language sql
as $$
  select jsonb_build_object('terms', '2026-12-01', 'privacy', '2026-12-01', 'message_review', '2026-12-01');
$$;

create function pg_temp.meta(p_birthdate text)
  returns jsonb
  language sql
as $$
  select jsonb_build_object('birthdate', p_birthdate, 'agreements', pg_temp.agreements());
$$;

-- 登録（auth.users への追加）の SQL
create function pg_temp.signup_sql(p_id uuid, p_meta jsonb)
  returns text
  language sql
as $$
  select format(
    'insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data) values (%L, %L, %L, %L, %L, %L::jsonb)',
    '00000000-0000-0000-0000-000000000000', p_id, 'authenticated', 'authenticated',
    p_id::text || '@example.test', p_meta
  );
$$;

-- 日本時間の今日から n 年前（+ d 日）の日付
create function pg_temp.years_ago(p_years integer, p_days integer)
  returns text
  language sql
as $$
  select to_char(
    ((now() at time zone 'Asia/Tokyo')::date - make_interval(years => p_years) + make_interval(days => p_days))::date,
    'YYYY-MM-DD'
  );
$$;


-- ---------------------------------------------------------------------
-- 登録を断る
-- ---------------------------------------------------------------------
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000001', jsonb_build_object('agreements', pg_temp.agreements())),
  'P0001', 'signup_birthdate_invalid', '生年月日なしは断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000002', '{}'::jsonb),
  'P0001', 'signup_birthdate_invalid', '付加情報が空なら断る'
);
select throws_ok(
  format('insert into auth.users (instance_id, id, aud, role, email) values (%L, %L, %L, %L, %L)',
    '00000000-0000-0000-0000-000000000000', 'a0000000-0000-4000-8000-000000000003',
    'authenticated', 'authenticated', 'nometa@example.test'),
  'P0001', 'signup_birthdate_invalid', '付加情報のない作成（招待など）は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000004', pg_temp.meta('2000/01/01')),
  'P0001', 'signup_birthdate_invalid', '日付の形でない生年月日は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000005', pg_temp.meta('2001-02-29')),
  'P0001', 'signup_birthdate_invalid', 'ない日付（うるう年でない2月29日）は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000006', pg_temp.meta('2000-13-01')),
  'P0001', 'signup_birthdate_invalid', 'ない月は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000007', pg_temp.meta('1899-12-31')),
  'P0001', 'signup_birthdate_invalid', '1900-01-01 より前は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000008',
    jsonb_build_object('birthdate', 20000101, 'agreements', pg_temp.agreements())),
  'P0001', 'signup_birthdate_invalid', '文字列でない生年月日は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-000000000009', pg_temp.meta(pg_temp.years_ago(20, 1))),
  'P0001', 'signup_underage', '20歳の誕生日の前日（日本時間の今日）は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-00000000000a', pg_temp.meta(pg_temp.years_ago(0, 1))),
  'P0001', 'signup_underage', '未来の生年月日は断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-00000000000b',
    jsonb_build_object('birthdate', '1990-01-01')),
  'P0001', 'signup_agreement_required', '同意なしは断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-00000000000c',
    jsonb_build_object('birthdate', '1990-01-01',
      'agreements', pg_temp.agreements() - 'message_review')),
  'P0001', 'signup_agreement_required', '文書が1つ欠けていれば断る'
);
select throws_ok(
  pg_temp.signup_sql('a0000000-0000-4000-8000-00000000000d',
    jsonb_build_object('birthdate', '1990-01-01',
      'agreements', pg_temp.agreements() || '{"terms": "2026-11-01"}'::jsonb)),
  'P0001', 'signup_agreement_outdated', '古い版への同意は断る'
);
select is(
  (select count(*) from public.users where id::text like 'a0000000-%'),
  0::bigint,
  '断った登録の users の行は残らない'
);
select is(
  (select count(*) from auth.users where id::text like 'a0000000-%'),
  0::bigint,
  '断った登録の auth.users の行は残らない'
);


-- ---------------------------------------------------------------------
-- 登録できる
-- ---------------------------------------------------------------------
select lives_ok(
  pg_temp.signup_sql('b0000000-0000-4000-8000-000000000001', pg_temp.meta(pg_temp.years_ago(20, 0))),
  '20歳の誕生日の当日（日本時間の今日）は登録できる'
);
select lives_ok(
  pg_temp.signup_sql('b0000000-0000-4000-8000-000000000002', pg_temp.meta('1900-01-01')),
  '1900-01-01 は登録できる'
);
select lives_ok(
  pg_temp.signup_sql('b0000000-0000-4000-8000-000000000003',
    pg_temp.meta('1990-05-05') || '{"role": "admin", "status": "suspended", "email_verified": false}'::jsonb),
  'ほかの鍵があっても登録できる（読まない）'
);
select results_eq(
  $$select role, status from public.users where id = 'b0000000-0000-4000-8000-000000000003'$$,
  $$values ('user'::text, 'active'::text)$$,
  '付加情報の role・status は使わない（常に user・active）'
);
select is(
  (select birthdate from private.user_birthdates where user_id = 'b0000000-0000-4000-8000-000000000003'),
  date '1990-05-05',
  '生年月日を user_birthdates に記録する'
);
select results_eq(
  $$select document, version from private.user_agreements
    where user_id = 'b0000000-0000-4000-8000-000000000003' order by document$$,
  $$values ('message_review'::text, '2026-12-01'::text), ('privacy', '2026-12-01'), ('terms', '2026-12-01')$$,
  '同意を3つの文書の現在の版で記録する'
);
update auth.users set raw_user_meta_data = '{"birthdate": "2015-01-01", "role": "admin"}'
  where id = 'b0000000-0000-4000-8000-000000000003';
select results_eq(
  $$select b.birthdate, u.role from private.user_birthdates as b
    join public.users as u on u.id = b.user_id
    where b.user_id = 'b0000000-0000-4000-8000-000000000003'$$,
  $$values (date '1990-05-05', 'user'::text)$$,
  '付加情報を後から書き換えても、生年月日・role は変わらない'
);


-- ---------------------------------------------------------------------
-- 年代（誕生日で変わる。日本時間の0時の前後、2月29日生まれ）
-- ---------------------------------------------------------------------
select is(private.age_group_at('1996-03-15', '2026-03-14 14:59:59+00'), '20s',
  '30歳の誕生日の前日の日本時間23:59:59 は 20s');
select is(private.age_group_at('1996-03-15', '2026-03-14 15:00:00+00'), '30s',
  '30歳の誕生日の当日の日本時間0:00 は 30s');
select is(private.age_group_at('1996-02-29', '2026-02-28 14:59:59+00'), '20s',
  '2月29日生まれ：うるう年でない年の2月28日は、まだ 20s');
select is(private.age_group_at('1996-02-29', '2026-02-28 15:00:00+00'), '30s',
  '2月29日生まれ：うるう年でない年は3月1日に 30s');
select is(private.age_group_at('2000-02-29', '2040-02-28 14:59:59+00'), '30s',
  '2月29日生まれ：うるう年の2月28日は、まだ 30s（39歳）');
select is(private.age_group_at('2000-02-29', '2040-02-28 15:00:00+00'), '40s',
  '2月29日生まれ：うるう年は2月29日に 40s');
select is(private.age_group_at('1990-06-01', '2010-06-01 03:00:00+00'), '20s', '20歳は 20s');
select is(private.age_group_at('1990-06-01', '2010-05-31 03:00:00+00'), null, '20歳未満は null');
select is(private.age_group_at('1990-06-01', '2030-05-31 03:00:00+00'), '30s', '39歳は 30s');
select is(private.age_group_at('1990-06-01', '2030-06-01 03:00:00+00'), '40s', '40歳は 40s');
select is(private.age_group_at('1990-06-01', '2040-06-01 03:00:00+00'), '50s', '50歳は 50s');
select is(private.age_group_at('1990-06-01', '2050-05-31 03:00:00+00'), '50s', '59歳は 50s');
select is(private.age_group_at('1990-06-01', '2050-06-01 03:00:00+00'), '60s_plus', '60歳は 60s_plus');
select is(private.age_group_at('1900-01-01', '2026-12-01 03:00:00+00'), '60s_plus', '126歳は 60s_plus');

set local timezone = 'America/Los_Angeles';
select is(private.jst_date('2026-03-14 15:00:00+00'), date '2026-03-15',
  '接続の時間帯の設定によらず、日本時間の日付で数える');
reset timezone;

-- get_profiles が今日の日付で計算した年代を返す（誕生日の前日と当日）
select lives_ok(
  pg_temp.signup_sql('c0000000-0000-4000-8000-000000000001', pg_temp.meta(pg_temp.years_ago(30, 1))),
  '明日30歳になる人を登録'
);
select lives_ok(
  pg_temp.signup_sql('c0000000-0000-4000-8000-000000000002', pg_temp.meta(pg_temp.years_ago(30, 0))),
  '今日30歳になった人を登録'
);
set local request.jwt.claims to '{"sub": "c0000000-0000-4000-8000-000000000001", "role": "authenticated", "aal": "aal1"}';
set local role authenticated;
select results_eq(
  $$select user_id, age_group from public.get_profiles(array[
      'c0000000-0000-4000-8000-000000000001',
      'c0000000-0000-4000-8000-000000000002']::uuid[]) order by user_id$$,
  $$values ('c0000000-0000-4000-8000-000000000001'::uuid, '20s'::text),
           ('c0000000-0000-4000-8000-000000000002', '30s')$$,
  'get_profiles の年代は、誕生日の当日に変わる'
);
reset role;

select * from finish();

rollback;
