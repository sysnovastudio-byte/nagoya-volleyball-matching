// 点検用の問い合わせ（supabase/checks/inspection.sql）の試験（docs/13 の3-5、PR 10。docs/06 の12章）
//
// GitHub Actions の「DB の試験」で、ほかの試験をすべて流した後の手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - ほかの試験が残した行を含め、問題のない DB では1行も返さない
// - わざと作った問題（下の PLANT）を、点検のすべての種類で見つける（試験が誤りを見つけられる）
// - わざと作った問題は取り消しで消え、点検の後に残らない
//
// 使い方：node supabase/tests/checks/inspection.mjs（`supabase start` の後）

import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import pg from "pg";

const status = JSON.parse(
  execFileSync("npx", ["supabase", "status", "-o", "json"], {
    encoding: "utf8",
    shell: process.platform === "win32",
  }),
);
if (!status.DB_URL) {
  console.log("not ok - supabase status の出力に DB_URL がない");
  process.exit(1);
}

const inspection = readFileSync(new URL("../../checks/inspection.sql", import.meta.url), "utf8");
// 点検の名前（inspection.sql の select '<名前>'）。どれも、わざと作った問題で見つかる必要がある
const names = [...inspection.matchAll(/^select '([a-z_]+)'/gm)].map((m) => m[1]);

// わざと作る問題。1つのトランザクションの中で流し、点検の後に取り消す（ROLLBACK）。
// 関数・トリガーが防ぐ形の問題も作るため、postgres で直接書き、いくつかの表のトリガーを止める（取り消しで戻る）。
// どの点検の名前も、ここで少なくとも1回は見つかる必要がある。
// .sql のファイルにしないのは、supabase test db が supabase/tests/ の下の .sql をすべて流すため
const PLANT = `
alter table public.event_participants disable trigger user;
alter table public.messages disable trigger user;

insert into public.users (id, role, status, withdrawal_requested_at, withdrawn_at) values
  -- H：主催者・P1・P2：参加者・X：ほかの人（どれも認証アカウントがない → user_without_auth）
  ('c4ec0000-0000-4000-8000-000000000001', 'user', 'active', null, null),
  ('c4ec0000-0000-4000-8000-000000000002', 'user', 'active', null, null),
  ('c4ec0000-0000-4000-8000-000000000003', 'user', 'active', null, null),
  ('c4ec0000-0000-4000-8000-000000000004', 'user', 'active', null, null),
  -- Q：退会の手続き中のまま2時間 → withdrawing_stalled
  ('c4ec0000-0000-4000-8000-000000000005', 'user', 'withdrawing', now() - interval '2 hours', null),
  -- W：退会した主催者
  ('c4ec0000-0000-4000-8000-000000000006', 'user', 'withdrawn', now() - interval '1 day', now() - interval '1 day'),
  -- S：措置なしで停止中 → status_action_mismatch
  ('c4ec0000-0000-4000-8000-000000000007', 'user', 'suspended', null, null);

-- Q にプロフィールと生年月日が残る → withdrawn_has_profile・withdrawn_has_birthdate
insert into public.profiles (user_id, nickname, experience_level)
values ('c4ec0000-0000-4000-8000-000000000005', '点検', 'beginner');
insert into private.user_birthdates (user_id, birthdate) values ('c4ec0000-0000-4000-8000-000000000005', '1990-01-01');

-- 募集：E（H、定員1）、EW（W の募集）、EH（H、1年より前に非表示）
insert into public.events (id, host_id, title, starts_at, ends_at, municipality, ward, target_levels, capacity, fee,
  client_request_id, status, cancelled_at, hidden_at) values
  ('c4ec0000-0000-4000-8000-0000000000e1', 'c4ec0000-0000-4000-8000-000000000001', '点検', now() + interval '2 days',
    now() + interval '2 days 2 hours', 'nagoya', 'naka', array['beginner'], 1, 0, gen_random_uuid(), 'open', null, null),
  ('c4ec0000-0000-4000-8000-0000000000e2', 'c4ec0000-0000-4000-8000-000000000006', '点検', now() - interval '3 days',
    now() - interval '3 days' + interval '2 hours', 'nagoya', 'naka', array['beginner'], 1, 0, gen_random_uuid(), 'open', null, null),
  ('c4ec0000-0000-4000-8000-0000000000e3', 'c4ec0000-0000-4000-8000-000000000001', '点検', now() - interval '500 days',
    now() - interval '500 days' + interval '2 hours', 'nagoya', 'naka', array['beginner'], 1, 0, gen_random_uuid(),
    'open', null, now() - interval '400 days');

-- W の募集の住所・写真の記録とファイルが残る → withdrawn_has_location・withdrawn_has_photo・withdrawn_has_photo_file
-- 小さい版のファイルがない → photo_file_missing
insert into public.event_locations (event_id, venue_name, address)
values ('c4ec0000-0000-4000-8000-0000000000e2', '体育館', '名古屋市中区');
insert into public.event_photos (id, event_id, host_id, sort_order, storage_path, byte_size, width, height,
  thumbnail_path, thumbnail_byte_size, thumbnail_width, thumbnail_height, consent_confirmed_at) values
  ('c4ec0000-0000-4000-8000-0000000000f1', 'c4ec0000-0000-4000-8000-0000000000e2', 'c4ec0000-0000-4000-8000-000000000006', 1,
    'c4ec0000-0000-4000-8000-0000000000e2/c4ec0000-0000-4000-8000-0000000000f1.jpg', 100, 100, 100,
    'c4ec0000-0000-4000-8000-0000000000e2/c4ec0000-0000-4000-8000-0000000000f1_thumb.jpg', 10, 10, 10, now()),
  -- EH の写真が非表示から1年を過ぎて残る → expired_hidden_photo
  ('c4ec0000-0000-4000-8000-0000000000f2', 'c4ec0000-0000-4000-8000-0000000000e3', 'c4ec0000-0000-4000-8000-000000000001', 1,
    'c4ec0000-0000-4000-8000-0000000000e3/c4ec0000-0000-4000-8000-0000000000f2.jpg', 100, 100, 100,
    'c4ec0000-0000-4000-8000-0000000000e3/c4ec0000-0000-4000-8000-0000000000f2_thumb.jpg', 10, 10, 10, now());
insert into storage.objects (bucket_id, name, created_at) values
  ('event-photos', 'c4ec0000-0000-4000-8000-0000000000e2/c4ec0000-0000-4000-8000-0000000000f1.jpg', now()),
  -- 記録のないファイル（2時間前） → orphan_photo_file
  ('event-photos', 'c4ec0000-0000-4000-8000-0000000000e1/c4ec0000-0000-4000-8000-0000000000f9.jpg', now() - interval '2 hours');

-- E に承認済みが2人（定員1） → over_capacity
insert into public.event_participants (event_id, host_id, user_id, attempt_no, status, decided_at) values
  ('c4ec0000-0000-4000-8000-0000000000e1', 'c4ec0000-0000-4000-8000-000000000001', 'c4ec0000-0000-4000-8000-000000000002', 1, 'approved', now()),
  ('c4ec0000-0000-4000-8000-0000000000e1', 'c4ec0000-0000-4000-8000-000000000001', 'c4ec0000-0000-4000-8000-000000000003', 1, 'approved', now());

-- H と P1 の会話に、X のメッセージ → message_sender_not_party
insert into public.conversations (id, event_id, host_id, inquirer_id, started_by)
values ('c4ec0000-0000-4000-8000-0000000000c1', 'c4ec0000-0000-4000-8000-0000000000e1',
  'c4ec0000-0000-4000-8000-000000000001', 'c4ec0000-0000-4000-8000-000000000002', 'c4ec0000-0000-4000-8000-000000000002');
insert into public.messages (conversation_id, sender_id, body, client_request_id)
values ('c4ec0000-0000-4000-8000-0000000000c1', 'c4ec0000-0000-4000-8000-000000000004', '点検', gen_random_uuid());

-- 91日前の通知 → expired_notification
insert into public.notifications (user_id, type, event_id, dedupe_key, created_at)
values ('c4ec0000-0000-4000-8000-000000000002', 'event_cancelled', 'c4ec0000-0000-4000-8000-0000000000e1', 'inspection', now() - interval '91 days');

-- 通報：R1（H について）、R2（対応の終了から1年を過ぎても控えが残る → expired_report_note）
insert into private.reports (id, reporter_id, subject_user_id, reported_user_id, reason, status, snapshot, snapshot_version, handled_at) values
  ('c4ec0000-0000-4000-8000-0000000000a1', 'c4ec0000-0000-4000-8000-000000000004', 'c4ec0000-0000-4000-8000-000000000001',
    'c4ec0000-0000-4000-8000-000000000001', 'other', 'open', '{}', 1, null),
  ('c4ec0000-0000-4000-8000-0000000000a2', 'c4ec0000-0000-4000-8000-000000000004', 'c4ec0000-0000-4000-8000-000000000002',
    'c4ec0000-0000-4000-8000-000000000002', 'other', 'dismissed', '{}', 1, now() - interval '400 days');
-- R1 で P2 を停止した措置。措置をした人は X（管理者の行はトリガーが TOTP を求めるため作らない）
-- （対象者が通報と違う → action_report_mismatch。P2 は利用中のまま → status_action_mismatch）
insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, reason_note, report_id)
values ('c4ec0000-0000-4000-8000-000000000004', 'c4ec0000-0000-4000-8000-000000000003', 'suspend', 'other', '点検',
  'c4ec0000-0000-4000-8000-0000000000a1');

-- users のない認証アカウント（未認証で31日前） → auth_without_user・expired_unverified_user
insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
values ('00000000-0000-0000-0000-000000000000', 'c4ec0000-0000-4000-8000-000000000009', 'authenticated', 'authenticated',
  'c4ec0000-0000-4000-8000-000000000009@example.test',
  '{"birthdate": "1990-01-01", "agreements": {"terms": "2026-12-01", "privacy": "2026-12-01", "message_review": "2026-12-01"}}');
update auth.users set created_at = now() - interval '31 days' where id = 'c4ec0000-0000-4000-8000-000000000009';
delete from private.user_agreements where user_id = 'c4ec0000-0000-4000-8000-000000000009';
delete from private.user_birthdates where user_id = 'c4ec0000-0000-4000-8000-000000000009';
delete from public.users where id = 'c4ec0000-0000-4000-8000-000000000009';

-- 権限・RLS が外れた状態
alter table public.blocks disable row level security;                                  -- rls_disabled
grant select on table private.reports to anon;                                         -- table_privilege
grant update (body) on table public.messages to authenticated;                         -- column_privilege
grant execute on function private.require_admin() to anon;                             -- function_anon_execute
grant execute on function private.start_withdrawal_by_operator(uuid) to service_role;  -- function_operator_only
grant create on schema private to authenticated;                                       -- private_schema_create
alter default privileges for role postgres in schema public grant select on tables to anon;  -- default_privilege
-- 検索の場所を固定せず、PUBLIC が実行できる SECURITY DEFINER → definer_search_path・function_public_execute
create function private.zz_inspection_probe() returns integer language sql security definer as 'select 1';
grant execute on function private.zz_inspection_probe() to public;
`;

let failures = 0;
let count = 0;
function check(ok, name, detail) {
  count += 1;
  console.log(`${ok ? "ok" : "not ok"} ${count} - ${name}`);
  if (!ok) {
    failures += 1;
    if (detail !== undefined) console.log(`# ${JSON.stringify(detail).slice(0, 1000)}`);
  }
}

const db = new pg.Client({ connectionString: status.DB_URL });
await db.connect();
try {
  check(names.length >= 20, "点検の名前を読み取れる", names);

  const clean = await db.query(inspection);
  check(clean.rows.length === 0, "問題のない DB では1行も返さない", clean.rows);

  await db.query("begin");
  try {
    await db.query(PLANT);
    const found = new Set((await db.query(inspection)).rows.map((r) => r.check));
    for (const name of names) check(found.has(name), `わざと作った問題を見つける：${name}`);
  } finally {
    await db.query("rollback");
  }

  const after = await db.query(inspection);
  check(after.rows.length === 0, "取り消した後は、また1行も返さない", after.rows);
} finally {
  await db.end();
}

console.log(`1..${count}`);
if (failures > 0) {
  console.log(`# ${failures} 件失敗`);
  process.exit(1);
}
