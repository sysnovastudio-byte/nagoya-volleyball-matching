// ブロックの同時の操作の試験（docs/13 の3-1・3-3、PR 6。docs/06 の5-0・5-3・8-3）
//
// 会話の試験（conversations.mjs）と同じ形で、開発用の依存の `pg` で接続を2本開き、同じ時に関数を呼ぶ。
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること（ブロックが確定した後に始まった判定は必ず拒否される。5-3）：
// - ブロックの確定を待った送信は、両方向とも断る（cannot_send）
// - ブロックの確定を待った会話の開始は、両方向とも断る（cannot_send）
// - ブロックの確定を待った申請は、両方向とも断る（counterpart_unavailable）
// - 先に始まった送信の確定を、ブロックが待つ（送信は通り、その後の送信は断る）
// - どの操作でもデッドロック（40P01）が起きない
//
// 使い方：node supabase/tests/concurrency/blocks.mjs（`supabase start` の後）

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
  await admin.query(
    `insert into public.profiles (user_id, nickname, experience_level) values ($1, $2, 'beginner')`,
    [id, `同時${id.slice(0, 4)}`],
  );
  return id;
}

async function createEvent(host, capacity, startsIn = "3 days") {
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
async function session(userId) {
  const client = new pg.Client({ connectionString: DB_URL });
  await client.connect();
  await client.query("begin");
  await client.query(`select set_config('request.jwt.claims', $1, true)`, [
    JSON.stringify({ sub: userId, role: "authenticated", aal: "aal1" }),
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

const BLOCK = "select public.block_user($1)";
const START = "select public.start_conversation($1) as id";
const SEND = "select * from public.send_message($1, $2, $3)";
const APPLY = "select public.apply_to_event($1) as id";

async function createConversation(eventId, inquirer) {
  const id = randomUUID();
  await admin.query(
    `insert into public.conversations (id, event_id, host_id, inquirer_id, started_by)
     select $1, e.id, e.host_id, $3, $3 from public.events as e where e.id = $2`,
    [id, eventId, inquirer],
  );
  return id;
}

async function unblockAll() {
  await admin.query("delete from public.blocks");
}

try {
  const host = await signup();
  const user = await signup();
  const conv = await createConversation(await createEvent(host, 5), user);

  // ブロックする人・される人の両方向で試す（主催者がブロック／問い合わせた人がブロック）
  for (const [blocker, blocked, label] of [
    [host, user, "主催者がブロック"],
    [user, host, "参加者がブロック"],
  ]) {
    // 1. 送信（ブロックした側・された側の両方）
    for (const sender of [blocker, blocked]) {
      const r = await race(
        { user: blocker, sql: BLOCK, params: [blocked] },
        { user: sender, sql: SEND, params: [conv, "送れる？", randomUUID()] },
      );
      const side = sender === blocker ? "した側" : "された側";
      check(
        r.blocked && r.a.ok && !r.b.ok && r.b.code === "cannot_send",
        `${label}：確定を待った送信（${side}）は断る`,
        r,
      );
      await unblockAll();
    }

    // 2. 会話の開始（問い合わせる人が、主催者の新しい募集で始める）
    {
      const ev = await createEvent(host, 5);
      const r = await race(
        { user: blocker, sql: BLOCK, params: [blocked] },
        { user, sql: START, params: [ev] },
      );
      check(
        r.blocked && r.a.ok && !r.b.ok && r.b.code === "cannot_send",
        `${label}：確定を待った会話の開始は断る`,
        r,
      );
      check(
        (
          await admin.query(
            "select 1 from public.conversations where event_id = $1",
            [ev],
          )
        ).rowCount === 0,
        `${label}：会話はできていない`,
      );
      await unblockAll();
    }

    // 3. 申請（参加者が、主催者の新しい募集に申請する）
    {
      const ev = await createEvent(host, 5);
      const r = await race(
        { user: blocker, sql: BLOCK, params: [blocked] },
        { user, sql: APPLY, params: [ev] },
      );
      check(
        r.blocked &&
          r.a.ok &&
          !r.b.ok &&
          r.b.code === "counterpart_unavailable",
        `${label}：確定を待った申請は断る`,
        r,
      );
      check(
        (
          await admin.query(
            "select 1 from public.event_participants where event_id = $1",
            [ev],
          )
        ).rowCount === 0,
        `${label}：申請はできていない`,
      );
      await unblockAll();
    }
  }

  // 4. 先に始まった送信の確定を、ブロックが待つ。その後の送信は断る
  {
    const r = await race(
      { user, sql: SEND, params: [conv, "先に送る", randomUUID()] },
      { user: host, sql: BLOCK, params: [user] },
    );
    check(
      r.blocked && r.a.ok && r.b.ok,
      "先に始まった送信は通り、ブロックはその確定を待つ",
      r,
    );
    const c = await session(user);
    const after = await call(c, SEND, [conv, "後で送る", randomUUID()]);
    await finish(c, after);
    check(
      !after.ok && after.code === "cannot_send",
      "ブロックの確定の後の送信は断る",
      after,
    );
    await unblockAll();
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
