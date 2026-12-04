// 通報・管理の同時の操作の試験（docs/13 の3-1・3-3、PR 8。docs/06 の5-0・5-9・8-4、docs/11 の4-2・4-4）
//
// ブロックの試験（blocks.mjs）と同じ形で、開発用の依存の `pg` で接続を2本開き、同じ時に関数を呼ぶ。
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - 同じ募集の同時の非表示：後の方はロックを待ち、非表示を見て断る（invalid_status）。措置も通知も1回だけ
// - 停止と応募：先に始まった応募は通り、停止がそれを取り下げる。停止の確定を待った応募は断る
//   （本人の応募は not_allowed、停止された人の募集への応募は event_closed）
// - 停止と承認：先に始まった承認は通り、停止がその参加をキャンセルして主催者へ1回通知する。
//   停止の確定を待った承認は断る（停止された人の承認待ちは取り下げ済み、停止された主催者は not_allowed）
// - 同じ人の同時の停止・解除：記録（措置）と状態が一致する
// - どの操作でもデッドロック（40P01）が起きない
//
// 使い方：node supabase/tests/concurrency/reports_admin.mjs（`supabase start` の後）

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
async function signup({ profile = true } = {}) {
  const id = randomUUID();
  await admin.query(
    `insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
     values ('00000000-0000-0000-0000-000000000000', $1, 'authenticated', 'authenticated', $2, $3)`,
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
  if (profile) {
    await admin.query(
      `insert into public.profiles (user_id, nickname, experience_level) values ($1, $2, 'beginner')`,
      [id, `同時${id.slice(0, 4)}`],
    );
  }
  return id;
}

// 管理者：確認済みの多要素認証を登録してから、運営者が role を変える（70_reports_admin.sql のトリガー）
async function createAdmin() {
  const id = await signup({ profile: false });
  await admin.query(
    `insert into auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
     values (gen_random_uuid(), $1, 'totp', 'verified', now(), now())`,
    [id],
  );
  await admin.query(`update public.users set role = 'admin' where id = $1`, [
    id,
  ]);
  return id;
}

async function createEvent(host) {
  const id = randomUUID();
  await admin.query(
    `insert into public.events (id, host_id, title, starts_at, ends_at, municipality, ward, target_levels,
       capacity, fee, client_request_id)
     values ($1, $2, '同時の試験', clock_timestamp() + interval '3 days', clock_timestamp() + interval '3 days 2 hours',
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

async function addEventReport(reporter, eventId) {
  const { rows } = await admin.query(
    `insert into private.reports (reporter_id, subject_user_id, event_id, reason, status, snapshot, snapshot_version)
     select $1, e.host_id, e.id, 'other', 'open', '{}', 1 from public.events as e where e.id = $2
     returning id`,
    [reporter, eventId],
  );
  return rows[0].id;
}

async function one(sql, params) {
  return (await admin.query(sql, params)).rows[0];
}

// ---------------------------------------------------------------------
// 利用者として接続し、トランザクションを始める
// ---------------------------------------------------------------------
async function session(userId, aal = "aal1") {
  const client = new pg.Client({ connectionString: DB_URL });
  await client.connect();
  await client.query("begin");
  await client.query(`select set_config('request.jwt.claims', $1, true)`, [
    JSON.stringify({ sub: userId, role: "authenticated", aal }),
  ]);
  await client.query("set local role authenticated");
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
    await client.query(result.ok ? "commit" : "rollback");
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
  const clientA = await session(a.user, a.aal);
  const clientB = await session(b.user, b.aal);
  const resultA = await call(clientA, a.sql, a.params);
  const pendingB = call(clientB, b.sql, b.params);
  const blocked = resultA.ok ? await waitUntilBlocked(clientB) : null;
  await finish(clientA, resultA);
  const resultB = await pendingB;
  await finish(clientB, resultB);
  return { a: resultA, b: resultB, blocked };
}

const HIDE = "select public.admin_hide_event($1, 'other')";
const SUSPEND =
  "select public.admin_suspend_user($1, 'harassment', '同時の試験') as impact";
const APPLY = "select public.apply_to_event($1) as id";
const APPROVE = "select public.approve_application($1)";

try {
  const adm = await createAdmin();
  const reporter = await signup();

  // 1. 同じ募集の同時の非表示（別々の通報から）
  {
    const host = await signup();
    const participant = await signup();
    const ev = await createEvent(host);
    await addApplication(ev, participant);
    const r1 = await addEventReport(reporter, ev);
    const r2 = await addEventReport(participant, ev);
    const r = await race(
      { user: adm, aal: "aal2", sql: HIDE, params: [r1] },
      { user: adm, aal: "aal2", sql: HIDE, params: [r2] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "invalid_status",
      "同時の非表示：後の方はロックを待ち、断る",
      r,
    );
    const actions = await one(
      `select count(*)::int as n from private.moderation_actions where action = 'hide_event' and event_id = $1`,
      [ev],
    );
    check(actions.n === 1, "同時の非表示：措置は1件だけ", actions);
    const { rows: notes } = await admin.query(
      `select user_id, type, count(*)::int as n from public.notifications where event_id = $1
       group by user_id, type order by user_id`,
      [ev],
    );
    check(
      notes.length === 2 &&
        notes.every((n) => n.type === "event_hidden" && n.n === 1),
      "同時の非表示：主催者と申請者に非表示が1件ずつ（中止の通知を重ねない）",
      notes,
    );
    const evRow = await one(
      `select status, hidden_at is not null as hidden from public.events where id = $1`,
      [ev],
    );
    check(
      evRow.status === "cancelled" && evRow.hidden,
      "同時の非表示：非表示と同時に中止",
      evRow,
    );
  }

  // 2a. 先に始まった本人の応募は通り、停止がそれを取り下げる
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const r = await race(
      { user: target, sql: APPLY, params: [ev] },
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
    );
    check(
      r.blocked && r.a.ok && r.b.ok,
      "停止と応募：先に始まった応募は通り、停止はその確定を待つ",
      r,
    );
    const app = await one(
      `select status from public.event_participants where event_id = $1 and user_id = $2`,
      [ev, target],
    );
    check(
      app?.status === "retracted",
      "停止と応募：待った停止が、通った応募を取り下げる",
      app,
    );
  }

  // 2b. 停止の確定を待った本人の応募は断る
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const r = await race(
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
      { user: target, sql: APPLY, params: [ev] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "not_allowed",
      "停止と応募：停止の確定を待った本人の応募は断る",
      r,
    );
    const n = await one(
      `select count(*)::int as n from public.event_participants where event_id = $1`,
      [ev],
    );
    check(n.n === 0, "停止と応募：応募はできていない", n);
  }

  // 2c. 停止の確定を待った、停止された人の募集への応募は断る（募集は中止）
  {
    const target = await signup();
    const other = await signup();
    const ev = await createEvent(target);
    const r = await race(
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
      { user: other, sql: APPLY, params: [ev] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "event_closed",
      "停止と応募：停止された人の募集への応募は、停止の確定を待って断る",
      r,
    );
  }

  // 3a. 先に始まった承認は通り、停止がその参加をキャンセルして主催者へ1回通知する
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const appId = await addApplication(ev, target);
    const r = await race(
      { user: host, sql: APPROVE, params: [appId] },
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
    );
    check(
      r.blocked && r.a.ok && r.b.ok,
      "停止と承認：先に始まった承認は通り、停止はその確定を待つ",
      r,
    );
    check(
      r.b.ok &&
        r.b.rows[0].impact.cancelled_participations === 1 &&
        r.b.rows[0].impact.retracted_applications === 0,
      "停止と承認：停止は承認済みの参加として数える",
      r.b,
    );
    const app = await one(
      `select status from public.event_participants where id = $1`,
      [appId],
    );
    check(
      app.status === "cancelled",
      "停止と承認：通った承認の参加をキャンセルする",
      app,
    );
    const note = await one(
      `select count(*)::int as n from public.notifications
       where user_id = $1 and participant_id = $2 and type = 'participation_cancelled'`,
      [host, appId],
    );
    check(note.n === 1, "停止と承認：主催者へキャンセルを1回通知する", note);
  }

  // 3b. 停止の確定を待った承認は断る（申請は取り下げ済み）
  {
    const host = await signup();
    const target = await signup();
    const ev = await createEvent(host);
    const appId = await addApplication(ev, target);
    const r = await race(
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
      { user: host, sql: APPROVE, params: [appId] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok,
      "停止と承認：停止の確定を待った承認は断る",
      r,
    );
    const app = await one(
      `select status from public.event_participants where id = $1`,
      [appId],
    );
    check(
      app.status === "retracted",
      "停止と承認：申請は取り下げのまま",
      app,
    );
  }

  // 3c. 停止の確定を待った、停止された主催者の承認は断る
  {
    const host = await signup();
    const applicant = await signup();
    const ev = await createEvent(host);
    const appId = await addApplication(ev, applicant);
    const r = await race(
      { user: adm, aal: "aal2", sql: SUSPEND, params: [host] },
      { user: host, sql: APPROVE, params: [appId] },
    );
    check(
      r.blocked && r.a.ok && !r.b.ok && r.b.code === "not_allowed",
      "停止と承認：停止された主催者の承認は、停止の確定を待って断る",
      r,
    );
    const app = await one(
      `select status from public.event_participants where id = $1`,
      [appId],
    );
    check(
      app.status === "pending",
      "停止と承認：申請は承認されていない（募集は中止）",
      app,
    );
  }

  // 4. 同じ人の同時の停止・解除（06の8-4）：記録と状態が一致する
  const UNSUSPEND = "select public.admin_unsuspend_user($1, '同時の試験')";
  const lastAction = (id) =>
    one(
      `select u.status,
         (select a.action from private.moderation_actions as a
          where a.target_user_id = u.id and a.action in ('suspend', 'unsuspend') order by a.id desc limit 1) as action,
         (select count(*)::int from private.moderation_actions as a where a.target_user_id = u.id) as actions
       from public.users as u where u.id = $1`,
      [id],
    );
  {
    // 4a. 同時の停止2つ：1つだけ通り、措置も1件
    const target = await signup();
    const r = await race(
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
    );
    const s = await lastAction(target);
    check(
      r.blocked && r.a.ok && !r.b.ok && s.status === "suspended" && s.action === "suspend" && s.actions === 1,
      "同じ人の同時の停止：後の停止は確定を待って断られ、措置は1件",
      { r, s },
    );
  }
  {
    // 4b. 解除と停止の同時実行：後の停止が確定を待ち、状態と最後の措置が一致する
    const target = await signup();
    const c = await session(adm, "aal2");
    await finish(c, await call(c, SUSPEND, [target]));
    const r = await race(
      { user: adm, aal: "aal2", sql: UNSUSPEND, params: [target] },
      { user: adm, aal: "aal2", sql: SUSPEND, params: [target] },
    );
    const s = await lastAction(target);
    check(
      r.blocked && r.a.ok && r.b.ok && s.status === "suspended" && s.action === "suspend" && s.actions === 3,
      "同じ人の同時の解除と停止：停止が解除の確定を待ち、状態と最後の措置が一致する",
      { r, s },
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
