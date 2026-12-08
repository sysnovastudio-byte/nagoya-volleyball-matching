-- =====================================================================
-- 試験用の募集を12件入れる（開発用プロジェクト volleiko-dev だけ。本番では使わない）
--
-- - 一覧のページ分け（1ページ10件）を手で試すため。内容はすべて架空
-- - 主催者は、この SQL で作る試験用の主催者（ログインできない）。実在の利用者を主催者にしない
-- - 開催日時は、実行した日の翌日から1日ずつ12日分（日本時間 19:00〜21:00）。日がたつと終わった募集になる
-- - 開催地は、名古屋市の区とほかの市を混ぜる（絞り込みも試せる）。応募はないため、すべて受付中
-- - 何度実行しても同じ（入れ済みの行は入れ直さない）。消すときは test_events_delete.sql
-- - supabase/seed/*.sql ではないため、db reset・supabase start では流れない（config.jsonc の seed）
-- - 実行：管理画面の SQL Editor に貼る（postgres の権限で動く。登録のトリガーが public.users などを作る）
-- =====================================================================

begin;

-- 試験用の主催者。登録のトリガー（private.handle_new_user）が読む生年月日と同意の版を付ける。
-- パスワードは空で、メール・パスワードのどちらでもログインできない
insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
  confirmation_token, recovery_token, email_change, email_change_token_new,
  email_change_token_current, phone_change, phone_change_token, reauthentication_token
)
values (
  '00000000-0000-0000-0000-000000000000',
  '5eed0000-0000-4000-8000-000000000001',
  'authenticated',
  'authenticated',
  'seed-host@example.invalid',
  '',
  now(),
  '{"provider": "email", "providers": ["email"]}',
  jsonb_build_object(
    'birthdate', '1990-04-01',
    'agreements', (select jsonb_object_agg(c.document, c.version) from private.current_document_versions() as c)
  ),
  now(),
  now(),
  '', '', '', '', '', '', '', ''
)
on conflict (id) do nothing;

insert into public.profiles (user_id, nickname, experience_level, bio)
values (
  '5eed0000-0000-4000-8000-000000000001',
  '試験用の主催者',
  'experienced',
  '開発用の試験の募集を出すための、架空の主催者です。'
)
on conflict (user_id) do nothing;

-- 募集12件。ID と二重送信の防止の値は番号から決め、2回目の実行で増えないようにする
with seed as (
  select
    n,
    md5('seed-event-' || n)::uuid as id,
    md5('seed-request-' || n)::uuid as request_id,
    ((now() at time zone 'Asia/Tokyo')::date + n + time '19:00') at time zone 'Asia/Tokyo' as starts_at,
    (array['nagoya', 'nagoya', 'nagoya', 'toyota', 'kasugai', 'okazaki'])[1 + (n - 1) % 6] as municipality,
    (array['naka', 'chikusa', 'kita', null, null, null])[1 + (n - 1) % 6] as ward
  from generate_series(1, 12) as n
)
insert into public.events (
  id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, kind,
  description, belongings, capacity, fee, client_request_id
)
select
  s.id,
  '5eed0000-0000-4000-8000-000000000001',
  '【試験用】架空の練習会 ' || s.n,
  s.starts_at,
  s.starts_at + interval '2 hours',
  s.municipality,
  s.ward,
  case s.n % 3
    when 0 then array['inexperienced', 'beginner']
    when 1 then array['beginner', 'experienced']
    else array['experienced']
  end,
  (array['mixed', 'men', 'women', null])[1 + s.n % 4],
  '開発用の試験の募集です。実際には開催しません。',
  '体育館シューズ',
  6 + s.n,
  300 + 100 * (s.n % 5),
  s.request_id
from seed as s
on conflict (id) do nothing;

insert into public.event_locations (event_id, venue_name, address, note)
select
  md5('seed-event-' || n)::uuid,
  '架空の体育館 ' || n,
  '架空の住所（試験用）' || n,
  null
from generate_series(1, 12) as n
on conflict (event_id) do nothing;

-- 入った件数（12 のはず）
select count(*) as test_events
from public.events
where host_id = '5eed0000-0000-4000-8000-000000000001';

commit;
