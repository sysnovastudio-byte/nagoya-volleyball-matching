// 通知の同時の操作の試験（docs/13 の3-1・3-3、PR 7。docs/06 の4-11・5-13・8-5）
//
// ブロックの試験（blocks.mjs）と同じ形で、開発用の依存の `pg` で接続を2本開き、同じ時に関数を呼ぶ。
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること（同じ出来事が同時に起きても通知が重複しない。5-13）：
// - 同じ募集の同時の中止：中止は1回だけ通り、中止の通知は1人1件
// - 同じ申請の同時の承認：承認は1回だけ通り、承認の通知は1件
// - 同じ鍵の通知を2つの接続で同時に作る（業務処理のロックを通さない場合）：一意制約で1件にまとまり、失敗しない
// - どの操作でもデッドロック（40P01）が起きない
//
// 使い方：node supabase/tests/concurrency/notifications.mjs（`supabase start` の後）

import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import pg from 'pg';

const status = JSON.parse(
  execFileSync('npx', ['supabase', 'status', '-o', 'json'], {
    encoding: 'utf8',
    shell: process.platform === 'win32',
  }),
);
const DB_URL = status.DB_URL;
if (!DB_URL) {
  console.log('not ok - supabase status の出力に DB_URL がない');
  process.exit(1);
}

let failures = 0;
let count = 0;
const errorCodes = [];

function check(ok, name, detail) {
  count += 1;
  if (ok) {
    console.log(`ok ${count} - ${name}`);
  } else {
    failures += 1;
    console.log(`not ok ${count} - ${name}`);
    if (detail !== undefined) console.log(`# ${JSON.stringify(detail).slice(0, 500)}`);
  }
}

const admin = new pg.Client({ connectionString: DB_URL });
await admin.connect();

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// ---------------------------------------------------------------------
// 準備（postgres で作る）
// ---------------------------------------------------------------------
async function signup() {
  const id = randomUUID();
  await admin.query(
    `insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
     values ('00000000-0000-0000-0000-000000000000', $1, 'authenticated', 'authenticated', $2, $3)`,
    [
      id,
      `${id}@example.test`,
      {
        birthdate: '1990-01-01',
        agreements: {
          terms: '2026-12-01',
          privacy: '2026-12-01',
          message_review: '2026-12-01',
        },
      },
    ],
  );
  await admin.query(
    `insert into public.profiles (user_id, nickname, experience_level) values ($1, $2, 'beginner')`,
    [id, `同時${id.slice(0, 4)}`],
  );
  return id;
}

async function createEvent(host, capacity, startsIn = '3 days') {
  const id = randomUUID();
  await admin.query(
    `insert into public.events (id, host_id, title, starts_at, ends_at, municipality, ward, target_levels,
       capacity, fee, client_request_id)
     values ($1, $2, '同時の試験', clock_timestamp() + $3::interval, clock_timestamp() + $3::interval + interval '2 hours',
       'nagoya', 'naka', array['beginner'], $4, 0, gen_random_uuid())`,
    [id, host, startsIn, capacity],
  );
  await admin.query(
    `insert into public.event_locations (event_id, address) values ($1, '名古屋市中区 1-1')`,
    [id],
  );
  return id;
}

// ---------------------------------------------------------------------
// 利用者として接続し、トランザクションを始める
// ---------------------------------------------------------------------
// userId が null なら postgres のまま（業務処理を通さずに通知の部品を呼ぶ試験）
async function session(userId) {
  const client = new pg.Client({ connectionString: DB_URL });
  await client.connect();
  await client.query('begin');
  if (userId === null) return client;
  await client.query(`select set_config('request.jwt.claims', $1, true)`, [
    JSON.stringify({ sub: userId, role: 'authenticated', aal: 'aal1' }),
  ]);
  await client.query('set local role authenticated');
  return client;
}

// 関数を呼び、成否と失敗のコード（例外の文言）を返す。失敗したトランザクションは取り消す
async function call(client, sql, params) {
  try {
    const { rows } = await client.query(sql, params);
    return { ok: true, rows };
  } catch (error) {
    errorCodes.push(error.code);
    return { ok: false, code: error.message, sqlstate: error.code };
  }
}

async function finish(client, result) {
  try {
    await client.query(result.ok ? 'commit' : 'rollback');
  } finally {
    await client.end();
  }
}

// B の接続がロックを待つまで待つ（最大5秒）
async function waitUntilBlocked(client) {
  for (let i = 0; i < 100; i += 1) {
    const { rows } = await admin.query(
      `select count(*)::int as n from pg_stat_activity where pid = $1 and wait_event_type = 'Lock'`,
      [client.processID],
    );
    if (rows[0].n > 0) return true;
    await sleep(50);
  }
  return false;
}

// A を先に実行してロックを持たせ、B がロックを待つのを確かめてから A を確定し、B の結果を得る
async function race(a, b) {
  const clientA = await session(a.user);
  const clientB = await session(b.user);
  const resultA = await call(clientA, a.sql, a.params);
  const pendingB = call(clientB, b.sql, b.params);
  const blocked = resultA.ok ? await waitUntilBlocked(clientB) : null;
  if (a.beforeCommit) await a.beforeCommit();
  await finish(clientA, resultA);
  const resultB = await pendingB;
  await finish(clientB, resultB);
  return { a: resultA, b: resultB, blocked };
}

const CANCEL = 'select public.cancel_event($1)';
const APPROVE = 'select public.approve_application($1)';
const NOTIFY_CANCELLED = "select private.notify_event($1, 'cancelled', null)";

// 申請の行を作る（pending）
async function createApplication(eventId, userId) {
  const id = randomUUID();
  await admin.query(
    `insert into public.event_participants (id, event_id, host_id, user_id, attempt_no, status)
     select $1, e.id, e.host_id, $3, 1, 'pending' from public.events as e where e.id = $2`,
    [id, eventId, userId],
  );
  return id;
}

// 募集の通知を、受け取った人と種類ごとに数える
async function noteCounts(eventId) {
  const { rows } = await admin.query(
    `select user_id, type, count(*)::int as n from public.notifications where event_id = $1
     group by user_id, type order by user_id, type`,
    [eventId],
  );
  return rows;
}

try {
  const host = await signup();
  const users = [];
  for (let i = 0; i < 3; i += 1) users.push(await signup());

  // 1. 同じ募集の同時の中止
  {
    const ev = await createEvent(host, 5);
    for (const u of users) await createApplication(ev, u);
    const r = await race(
      { user: host, sql: CANCEL, params: [ev] },
      { user: host, sql: CANCEL, params: [ev] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === 'not_cancellable',
      '同時の中止は1回だけ通る',
      r,
    );
    const rows = await noteCounts(ev);
    const cancelled = rows.filter((x) => x.type === 'event_cancelled');
    check(
      cancelled.length === users.length && cancelled.every((x) => x.n === 1),
      '中止の通知は、承認待ちの人に1人1件',
      rows,
    );
  }

  // 2. 同じ申請の同時の承認
  {
    const ev = await createEvent(host, 5);
    const ap = await createApplication(ev, users[0]);
    const r = await race(
      { user: host, sql: APPROVE, params: [ap] },
      { user: host, sql: APPROVE, params: [ap] },
    );
    check(r.blocked && r.a.ok && !r.b.ok, '同時の承認は1回だけ通る', r);
    const rows = await noteCounts(ev);
    const approved = rows.filter((x) => x.type === 'application_approved');
    check(approved.length === 1 && approved[0].n === 1, '承認の通知は1件', rows);
  }

  // 3. 同じ鍵の通知を、業務処理のロックを通さずに2つの接続で同時に作る（一意制約だけで防ぐ）
  {
    const ev = await createEvent(host, 5);
    for (const u of users) await createApplication(ev, u);
    const r = await race(
      { user: null, sql: NOTIFY_CANCELLED, params: [ev] },
      { user: null, sql: NOTIFY_CANCELLED, params: [ev] },
    );
    check(r.blocked && r.a.ok && r.b.ok, '2本目は1本目の確定を待ち、どちらも失敗しない', r);
    const rows = await noteCounts(ev);
    check(
      rows.length === users.length && rows.every((x) => x.type === 'event_cancelled' && x.n === 1),
      '同じ鍵の通知は1人1件',
      rows,
    );
  }

  check(!errorCodes.includes('40P01'), 'どの操作でもデッドロックは起きない', errorCodes);
} catch (error) {
  check(false, `試験の途中で止まった：${error.message}`);
} finally {
  await admin.end();
}

console.log(`1..${count}`);
if (failures > 0) {
  console.log(`# ${failures} 件失敗`);
  process.exit(1);
}
