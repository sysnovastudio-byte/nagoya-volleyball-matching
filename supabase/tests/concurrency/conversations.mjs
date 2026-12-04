// 会話・メッセージの同時の操作の試験（docs/13 の3-1・3-3、PR 5。docs/06 の4-7・5-0・5-6・5-10・8-3）
//
// 申請の試験（applications.mjs）と同じ形で、開発用の依存の `pg` で接続を2本以上開き、同じ時に関数を呼ぶ。
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - 同じ人の同時の会話の開始：会話は1つにまとまり、どちらも同じ会話を返す
// - 主催者（申請の ID）と問い合わせた人（募集の ID）の同時の開始：会話は1つにまとまる
// - 会話の開始の上限（1日10件）の直前の同時の開始：上限を超えない
// - 送信の上限（1分10通）の直前の同時の送信：上限を超えない
// - 同じ client_request_id の同時の送信：メッセージは1通
// - 両方の当事者の一斉の送信：会話の中で seq と created_at の順がそろう
// - どの操作でもデッドロック（40P01）が起きない
//
// 使い方：node supabase/tests/concurrency/conversations.mjs（`supabase start` の後）

import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import pg from 'pg';

const status = JSON.parse(
  execFileSync('npx', ['supabase', 'status', '-o', 'json'], { encoding: 'utf8', shell: process.platform === 'win32' }),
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
        agreements: { terms: '2026-12-01', privacy: '2026-12-01', message_review: '2026-12-01' },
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
  await admin.query(`insert into public.event_locations (event_id, address) values ($1, '名古屋市中区 1-1')`, [id]);
  return id;
}

// 申請の行を作る（pending で作り、approved にするときは状態を変える）
async function createApplication(eventId, userId, approved = false) {
  const id = randomUUID();
  await admin.query(
    `insert into public.event_participants (id, event_id, host_id, user_id, attempt_no, status)
     select $1, e.id, e.host_id, $3, 1, 'pending' from public.events as e where e.id = $2`,
    [id, eventId, userId],
  );
  if (approved) {
    await admin.query(
      `update public.event_participants set status = 'approved', decided_at = now() where id = $1`,
      [id],
    );
  }
  return id;
}

async function eventCounts(eventId) {
  const { rows } = await admin.query(
    `select e.capacity,
       (select count(*)::int from public.event_participants as ep where ep.event_id = e.id and ep.status = 'approved') as approved,
       (select count(*)::int from public.event_participants as ep
          where ep.event_id = e.id and ep.status in ('pending', 'approved')) as active
     from public.events as e where e.id = $1`,
    [eventId],
  );
  return rows[0];
}

async function statusOf(participantId) {
  const { rows } = await admin.query('select status from public.event_participants where id = $1', [participantId]);
  return rows[0]?.status;
}

// ---------------------------------------------------------------------
// 利用者として接続し、トランザクションを始める
// ---------------------------------------------------------------------
async function session(userId) {
  const client = new pg.Client({ connectionString: DB_URL });
  await client.connect();
  await client.query('begin');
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

const START = 'select public.start_conversation($1) as id';
const START_HOST = 'select public.start_conversation(p_participant_id => $1) as id';
const SEND = 'select * from public.send_message($1, $2, $3)';

async function conversationsOf(eventId) {
  const { rows } = await admin.query('select id from public.conversations where event_id = $1', [eventId]);
  return rows.map((r) => r.id);
}

// 会話を作る（問い合わせた人が開始）
async function createConversation(eventId, inquirer) {
  const id = randomUUID();
  await admin.query(
    `insert into public.conversations (id, event_id, host_id, inquirer_id, started_by)
     select $1, e.id, e.host_id, $3, $3 from public.events as e where e.id = $2`,
    [id, eventId, inquirer],
  );
  return id;
}

try {
  const host = await signup();
  const users = [];
  for (let i = 0; i < 4; i += 1) users.push(await signup());

  // -------------------------------------------------------------------
  // 1. 同じ人の同時の会話の開始
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 5);
    const r = await race(
      { user: users[0], sql: START, params: [ev] },
      { user: users[0], sql: START, params: [ev] },
    );
    check(r.blocked, '同じ人の開始：2本目はロックを待つ');
    check(r.a.ok && r.b.ok && r.a.rows[0].id === r.b.rows[0].id, '同じ人の同時の開始は、どちらも同じ会話を返す', r);
    const ids = await conversationsOf(ev);
    check(ids.length === 1, '会話は1つ', ids);
  }

  // -------------------------------------------------------------------
  // 2. 主催者（申請の ID）と問い合わせた人（募集の ID）の同時の開始（両方の順で）
  // -------------------------------------------------------------------
  for (const hostFirst of [true, false]) {
    const ev = await createEvent(host, 5);
    const ap = await createApplication(ev, users[1]);
    const byHost = { user: host, sql: START_HOST, params: [ap] };
    const byUser = { user: users[1], sql: START, params: [ev] };
    const r = await race(hostFirst ? byHost : byUser, hostFirst ? byUser : byHost);
    const label = hostFirst ? '主催者が先' : '問い合わせた人が先';
    check(r.blocked, `${label}：2本目は確定を待つ`);
    check(r.a.ok && r.b.ok && r.a.rows[0].id === r.b.rows[0].id, `${label}：どちらも同じ会話を返す`, r);
    const ids = await conversationsOf(ev);
    check(ids.length === 1, `${label}：会話は1つ`, ids);
  }

  // -------------------------------------------------------------------
  // 3. 会話の開始の上限の直前の同時の開始（直近24時間に9件ある人が、別々の募集で同時に開始）
  // -------------------------------------------------------------------
  {
    const user = users[2];
    for (let i = 0; i < 9; i += 1) await createConversation(await createEvent(host, 5), user);
    const evA = await createEvent(host, 5);
    const evB = await createEvent(host, 5);
    const r = await race(
      { user, sql: START, params: [evA] },
      { user, sql: START, params: [evB] },
    );
    check(r.blocked && r.a.ok && !r.b.ok && r.b.code === 'rate_limited',
      '上限の直前の同時の開始は、1件だけ通り、上限（10件）を超えない', r);
    const { rows } = await admin.query(
      'select count(*)::int as n from public.conversations where started_by = $1', [user],
    );
    check(rows[0].n === 10, '始めた会話は10件', rows[0]);
  }

  // -------------------------------------------------------------------
  // 4. 送信の上限の直前の同時の送信（直近1分に9通ある人が同時に送信）
  // -------------------------------------------------------------------
  {
    const user = users[3];
    const conv = await createConversation(await createEvent(host, 5), user);
    for (let i = 0; i < 9; i += 1) {
      await admin.query(
        `insert into public.messages (conversation_id, sender_id, body, client_request_id)
         values ($1, $2, $3, gen_random_uuid())`,
        [conv, user, `m${i}`],
      );
    }
    const r = await race(
      { user, sql: SEND, params: [conv, 'A', randomUUID()] },
      { user, sql: SEND, params: [conv, 'B', randomUUID()] },
    );
    check(r.blocked && r.a.ok && !r.b.ok && r.b.code === 'rate_limited',
      '上限の直前の同時の送信は、1通だけ通り、上限（1分10通）を超えない', r);

    // 上限に達した後に一斉に5通送っても、上限を超えない
    const clients = await Promise.all(Array.from({ length: 5 }, () => session(user)));
    const results = await Promise.all(
      clients.map(async (client, i) => {
        const result = await call(client, SEND, [conv, `C${i}`, randomUUID()]);
        await finish(client, result);
        return result;
      }),
    );
    check(results.every((x) => !x.ok && x.code === 'rate_limited'), '上限に達した後の一斉の送信は、すべて断る', results);
    const { rows } = await admin.query('select count(*)::int as n from public.messages where sender_id = $1', [user]);
    check(rows[0].n === 10, '送信は10通', rows[0]);
  }

  // -------------------------------------------------------------------
  // 5. 同じ client_request_id の同時の送信
  // -------------------------------------------------------------------
  {
    const user = users[0];
    const conv = await createConversation(await createEvent(host, 5), user);
    const requestId = randomUUID();
    const r = await race(
      { user, sql: SEND, params: [conv, '一度だけ', requestId] },
      { user, sql: SEND, params: [conv, '一度だけ', requestId] },
    );
    check(r.blocked && r.a.ok && r.b.ok && r.a.rows[0].id === r.b.rows[0].id,
      '同じ client_request_id の同時の送信は、どちらも同じメッセージを返す', r);
    const { rows } = await admin.query('select count(*)::int as n from public.messages where conversation_id = $1', [conv]);
    check(rows[0].n === 1, 'メッセージは1通', rows[0]);
  }

  // -------------------------------------------------------------------
  // 6. 両方の当事者が一斉に送信しても、会話の中で seq と created_at の順がそろう（06の8-3）
  // -------------------------------------------------------------------
  {
    const host2 = await signup();
    const user = await signup();
    const conv = await createConversation(await createEvent(host2, 5), user);
    const senders = [host2, user, host2, user, host2, user, host2, user];
    const clients = await Promise.all(senders.map((u) => session(u)));
    const results = await Promise.all(
      clients.map(async (client, i) => {
        const result = await call(client, SEND, [conv, `P${i}`, randomUUID()]);
        await finish(client, result);
        return result;
      }),
    );
    check(results.every((x) => x.ok), '一斉の送信はすべて通る', results);
    const { rows } = await admin.query(
      `select count(*)::int as n,
         bool_and(prev is null or created_at >= prev) as ordered
       from (select created_at, lag(created_at) over (order by seq) as prev
             from public.messages where conversation_id = $1) as m`,
      [conv],
    );
    check(rows[0].n === 8 && rows[0].ordered, '一斉の送信でも、seq の順と created_at の順がそろう', rows[0]);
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
