// 退会の同時の操作の試験（docs/13 の3-1・3-3、PR 9。docs/06 の5-0・5-8・8-5）
//
// 通報・管理の試験（reports_admin.mjs）と同じ形で、開発用の依存の `pg` で接続を2本開き、同じ時に関数を呼ぶ。
// 退会（request_withdrawal）は Edge Function と同じく service_role で呼ぶ。
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - 退会と応募：先に始まった応募は通り、退会がそれを取り下げる。退会の確定を待った応募は断る（not_allowed）
// - 退会と承認：先に始まった承認は通り、退会がその参加をキャンセルして主催者へ1回通知する。
//   退会の確定を待った承認は断る（申請は取り下げ済み）
// - 退会と送信：先に始まった本人の送信は通る。退会の確定を待った本人の送信は not_allowed、相手の送信は cannot_send
// - 退会とプロフィールの保存：どちらの順でもプロフィールが残らない
// - どの操作でもデッドロック（40P01）が起きない
//
// 使い方：node supabase/tests/concurrency/withdrawal.mjs（`supabase start` の後）

import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import pg from "pg";

const status = JSON.parse(
  execFileSync("npx", ["supabase", "status", "-o", "json"], {
    encoding: "utf8",
    shell: process.platform === "win32",
  }),
);
const DB_URL = status.DB_URL;
if (!DB_URL) {
  console.log("not ok - supabase status の出力に DB_URL がない");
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
    if (detail !== undefined)
      console.log(`# ${JSON.stringify(detail).slice(0, 500)}`);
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
    `insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data, email_confirmed_at)
     values ('00000000-0000-0000-0000-000000000000', $1, 'authenticated', 'authenticated', $2, $3, now())`,
    [
      id,
      `${id}@example.test`,
      {
        birthdate: "1990-01-01",
        agreements: {
          terms: "2026-12-01",
          privacy: "2026-12-01",
          message_review: "2026-12-01",
        },
      },
    ],
  );
  await admin.query(
    `insert into public.profiles (user_id, nickname, experience_level) values ($1, $2, 'beginner')`,
    [id, `退会${id.slice(0, 4)}`],
  );
  return id;
}

// 募集を作る。p_past なら終わった募集（主催者が退会できる）
async function createEvent(host, past = false) {
  const id = randomUUID();
  const offset = past ? "- interval '3 days'" : "+ interval '3 days'";
  await admin.query(
    `insert into public.events (id, host_id, title, starts_at, ends_at, municipality, ward, target_levels,
       capacity, fee, client_request_id)
     values ($1, $2, '同時の試験', clock_timestamp() ${offset}, clock_timestamp() ${offset} + interval '2 hours',
       'nagoya', 'naka', array['beginner'], 5, 0, gen_random_uuid())`,
    [id, host],
  );
  await admin.query(
    `insert into public.event_locations (event_id, address) values ($1, '名古屋市中区 1-1')`,
    [id],
  );
  return id;
}

async function addApplication(eventId, userId) {
  const { rows } = await admin.query(
    `insert into public.event_participants (event_id, host_id, user_id, attempt_no, status)
     select e.id, e.host_id, $2, 1, 'pending' from public.events as e where e.id = $1
     returning id`,
    [eventId, userId],
  );
  return rows[0].id;
}

async function addConversation(eventId, inquirer) {
  const { rows } = await admin.query(
    `insert into public.conversations (event_id, host_id, inquirer_id, started_by)
     select e.id, e.host_id, $2, $2 from public.events as e where e.id = $1
     returning id`,
    [eventId, inquirer],
  );
  return rows[0].id;
}

async function one(sql, params) {
  return (await admin.query(sql, params)).rows[0];
}

// ---------------------------------------------------------------------
// 利用者（または service_role）として接続し、トランザクションを始める
// ---------------------------------------------------------------------
async function session(userId) {
  const client = new pg.Client({ connectionString: DB_URL });
  await client.connect();
  await client.query("begin");
  if (userId === "service_role") {
    await client.query("set local role service_role");
  } else {
    await client.query(`select set_config('request.jwt.claims', $1, true)`, [
      JSON.stringify({ sub: userId, role: "authenticated", aal: "aal1" }),
    ]);
    await client.query("set local role authenticated");
  }
  return client;
}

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
    await client.query(result.ok ? "commit" : "rollback");
  } finally {
    await client.end();
  }
}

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
  await finish(clientA, resultA);
  const resultB = await pendingB;
  await finish(clientB, resultB);
  return { a: resultA, b: resultB, blocked };
}

const WITHDRAW = "select public.request_withdrawal($1)";
const APPLY = "select public.apply_to_event($1) as id";
const APPROVE = "select public.approve_application($1)";
const SEND =
  "select * from public.send_message($1, '同時の試験', gen_random_uuid())";
const SR = "service_role";

try {
  // 1a. 先に始まった応募は通り、退会がそれを取り下げる
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const r = await race(
      { user: target, sql: APPLY, params: [ev] },
      { user: SR, sql: WITHDRAW, params: [target] },
    );
    check(
      r.blocked && r.a.ok && r.b.ok,
      "退会と応募：先に始まった応募は通り、退会はその確定を待つ",
      r,
    );
    const app = await one(
      `select status from public.event_participants where event_id = $1 and user_id = $2`,
      [ev, target],
    );
    check(
      app?.status === "retracted",
      "退会と応募：待った退会が、通った応募を取り下げる",
      app,
    );
  }

  // 1b. 退会の確定を待った本人の応募は断る
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const r = await race(
      { user: SR, sql: WITHDRAW, params: [target] },
      { user: target, sql: APPLY, params: [ev] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "not_allowed",
      "退会と応募：退会の確定を待った本人の応募は断る",
      r,
    );
    const n = await one(
      `select count(*)::int as n from public.event_participants where event_id = $1`,
      [ev],
    );
    check(n.n === 0, "退会と応募：応募はできていない", n);
  }

  // 2a. 先に始まった承認は通り、退会がその参加をキャンセルして主催者へ1回通知する
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const appId = await addApplication(ev, target);
    const r = await race(
      { user: host, sql: APPROVE, params: [appId] },
      { user: SR, sql: WITHDRAW, params: [target] },
    );
    check(
      r.blocked && r.a.ok && r.b.ok,
      "退会と承認：先に始まった承認は通り、退会はその確定を待つ",
      r,
    );
    const app = await one(
      `select status from public.event_participants where id = $1`,
      [appId],
    );
    check(
      app.status === "cancelled",
      "退会と承認：通った承認の参加をキャンセルする",
      app,
    );
    const note = await one(
      `select count(*)::int as n from public.notifications
       where user_id = $1 and participant_id = $2 and type = 'participation_cancelled'`,
      [host, appId],
    );
    check(note.n === 1, "退会と承認：主催者へキャンセルを1回通知する", note);
  }

  // 2b. 退会の確定を待った承認は断る（申請は取り下げ済み）
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const appId = await addApplication(ev, target);
    const r = await race(
      { user: SR, sql: WITHDRAW, params: [target] },
      { user: host, sql: APPROVE, params: [appId] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok,
      "退会と承認：退会の確定を待った承認は断る",
      r,
    );
    const app = await one(
      `select status from public.event_participants where id = $1`,
      [appId],
    );
    check(
      app.status === "retracted",
      "退会と承認：申請は取り下げのまま",
      app,
    );
  }

  // 3a. 先に始まった本人の送信は通り、退会はその確定を待つ
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host, true);
    const conv = await addConversation(ev, target);
    const r = await race(
      { user: target, sql: SEND, params: [conv] },
      { user: SR, sql: WITHDRAW, params: [target] },
    );
    check(
      r.blocked && r.a.ok && r.b.ok,
      "退会と送信：先に始まった本人の送信は通り、退会はその確定を待つ",
      r,
    );
  }

  // 3b. 退会の確定を待った本人の送信は断る
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host, true);
    const conv = await addConversation(ev, target);
    const r = await race(
      { user: SR, sql: WITHDRAW, params: [target] },
      { user: target, sql: SEND, params: [conv] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "not_allowed",
      "退会と送信：退会の確定を待った本人の送信は断る",
      r,
    );
  }

  // 3c. 退会の確定を待った相手の送信は断る（相手の事情は cannot_send にまとめる）
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host, true);
    const conv = await addConversation(ev, target);
    const r = await race(
      { user: SR, sql: WITHDRAW, params: [target] },
      { user: host, sql: SEND, params: [conv] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "cannot_send",
      "退会と送信：退会の確定を待った相手の送信は断る",
      r,
    );
    const n = await one(
      `select count(*)::int as n from public.messages where conversation_id = $1`,
      [conv],
    );
    check(n.n === 0, "退会と送信：メッセージは増えていない", n);
  }

  // 4. 退会とプロフィールの保存の同時実行（06の8-5）：どちらの順でもプロフィールが残らない
  const SAVE = "select public.save_profile('同時の保存', 'beginner', null, null)";
  const profiles = (id) =>
    one("select count(*)::int as n from public.profiles where user_id = $1", [id]);
  {
    const target = await signup();
    const r = await race(
      { user: target, sql: SAVE, params: [] },
      { user: SR, sql: WITHDRAW, params: [target] },
    );
    const n = await profiles(target);
    check(
      r.blocked && r.a.ok && r.b.ok && n.n === 0,
      "退会とプロフィールの保存：先に始まった保存は通り、退会がその確定を待って消す",
      { r, n },
    );
  }
  {
    const target = await signup();
    const r = await race(
      { user: SR, sql: WITHDRAW, params: [target] },
      { user: target, sql: SAVE, params: [] },
    );
    const n = await profiles(target);
    check(
      r.blocked && r.a.ok && !r.b.ok && n.n === 0,
      "退会とプロフィールの保存：退会の確定を待った保存は断り、プロフィールは残らない",
      { r, n },
    );
  }

  check(
    !errorCodes.includes("40P01"),
    "どの操作でもデッドロックは起きない",
    errorCodes,
  );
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
console.log(`# ${count} 件すべて成功`);
