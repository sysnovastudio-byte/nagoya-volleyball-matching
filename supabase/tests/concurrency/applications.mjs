// 申請の同時の操作の試験（docs/13 の3-1・3-3、PR 4。docs/06 の5-0・5-1・5-2・5-10・8-2）
//
// pgTAP は1つのトランザクションの中で動くため、同時の操作を試せない。ここでは、開発用の依存の `pg` で
// DB への接続を2本以上開き、同じ時に関数を呼ぶ【2026-11-30 ユーザーの決定：pg を開発用の依存に加える】。
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - 同じ申請への同時の承認：1回だけ通る
// - 定員1の募集への別々の申請の同時の承認：承認済みが定員を超えない
// - 満員での同時の承認（どちらも「定員＋1」を指定）：定員は1だけ増え、承認済みが定員を超えない
// - 多数の同時の承認（Promise.all）：承認済みがちょうど定員になる
// - 同じ人の同時の申請：有効な申請は1件
// - 承認と取り下げ、承認の取り消しとキャンセルの同時実行：先に確定した方だけが通り、状態の組み合わせが正しい
// - 回数の上限の直前の同時の申請：上限を超えない
// - ロックを待つ間に開催開始を過ぎた承認は断られる
// - どの操作でもデッドロック（40P01）が起きない
//
// 決まった順に待ち合わせるため、A の操作でロックを取った後、B の操作がロックを待っていることを
// pg_stat_activity で確かめてから A を確定する。
//
// 使い方：node supabase/tests/concurrency/applications.mjs（`supabase start` の後）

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
    await client.query(sql, params);
    return { ok: true };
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

const APPROVE = 'select public.approve_application($1, $2)';
const APPLY = 'select public.apply_to_event($1)';
const RETRACT = 'select public.retract_application($1)';
const CANCEL = 'select public.cancel_participation($1)';
const REVOKE = 'select public.revoke_approval($1, $2)';

try {
  const host = await signup();
  const users = [];
  for (let i = 0; i < 12; i += 1) users.push(await signup());

  // -------------------------------------------------------------------
  // 1. 同じ申請への同時の承認
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 5);
    const ap = await createApplication(ev, users[0]);
    const r = await race(
      { user: host, sql: APPROVE, params: [ap, null] },
      { user: host, sql: APPROVE, params: [ap, null] },
    );
    check(r.blocked, '同じ申請の承認：2本目はロックを待つ');
    check(r.a.ok && !r.b.ok && r.b.code === 'invalid_status', '同じ申請への同時の承認は1回だけ通る', r);
    const c = await eventCounts(ev);
    check(c.approved === 1, '承認済みは1人', c);
  }

  // -------------------------------------------------------------------
  // 2. 定員1の募集への別々の申請の同時の承認（定員を増やす指定なし）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 1);
    const ap1 = await createApplication(ev, users[0]);
    const ap2 = await createApplication(ev, users[1]);
    const r = await race(
      { user: host, sql: APPROVE, params: [ap1, null] },
      { user: host, sql: APPROVE, params: [ap2, null] },
    );
    check(r.blocked, '定員1の承認：2本目はロックを待つ');
    check(r.a.ok && !r.b.ok && r.b.code === 'capacity_full', '定員1への同時の承認は1件だけ通り、もう1件は満員で断る', r);
    const c = await eventCounts(ev);
    check(c.approved === 1 && c.capacity === 1, '承認済みは定員を超えない（定員1・承認済み1）', c);
  }

  // -------------------------------------------------------------------
  // 3. 満員での同時の承認（どちらも「定員＋1」を指定）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 1);
    await createApplication(ev, users[0], true);
    const ap2 = await createApplication(ev, users[1]);
    const ap3 = await createApplication(ev, users[2]);
    const r = await race(
      { user: host, sql: APPROVE, params: [ap2, 2] },
      { user: host, sql: APPROVE, params: [ap3, 2] },
    );
    check(r.blocked, '満員の承認：2本目はロックを待つ');
    check(r.a.ok && !r.b.ok && r.b.code === 'capacity_full',
      '満員での同時の承認は、先の1件だけが定員を増やして通り、古い定員の指定は断る', r);
    const c = await eventCounts(ev);
    check(c.capacity === 2 && c.approved === 2, '定員は1だけ増え（2）、承認済みは定員と同じ（2）', c);
  }

  // -------------------------------------------------------------------
  // 4. 多数の同時の承認（10件を一斉に。定員3）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 3);
    const aps = [];
    for (let i = 0; i < 10; i += 1) aps.push(await createApplication(ev, users[i]));
    const clients = await Promise.all(aps.map(() => session(host)));
    const results = await Promise.all(
      clients.map(async (client, i) => {
        const result = await call(client, APPROVE, [aps[i], null]);
        await finish(client, result);
        return result;
      }),
    );
    const okCount = results.filter((x) => x.ok).length;
    const fullCount = results.filter((x) => !x.ok && x.code === 'capacity_full').length;
    check(okCount === 3 && fullCount === 7, '10件の同時の承認は、定員の3件だけ通り、ほかは満員で断る', results);
    const c = await eventCounts(ev);
    check(c.approved === 3 && c.capacity === 3, '承認済みは定員を超えない（定員3・承認済み3）', c);
  }

  // -------------------------------------------------------------------
  // 5. 同じ人の同時の申請
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 2);
    const r = await race(
      { user: users[3], sql: APPLY, params: [ev] },
      { user: users[3], sql: APPLY, params: [ev] },
    );
    check(r.blocked, '同じ人の申請：2本目はロックを待つ');
    check(r.a.ok && !r.b.ok && r.b.code === 'already_applied', '同じ人の同時の申請は1件だけ通る', r);
    const c = await eventCounts(ev);
    check(c.active === 1, '有効な申請は1件', c);

    // 待ち合わせなしで一斉に送る
    const ev2 = await createEvent(host, 2);
    const clients = await Promise.all([session(users[4]), session(users[4]), session(users[4])]);
    const results = await Promise.all(
      clients.map(async (client) => {
        const result = await call(client, APPLY, [ev2]);
        await finish(client, result);
        return result;
      }),
    );
    check(
      results.filter((x) => x.ok).length === 1 && results.filter((x) => x.code === 'already_applied').length === 2,
      '一斉に3回送った申請も1件だけ通る',
      results,
    );
    const c2 = await eventCounts(ev2);
    check(c2.active === 1, '有効な申請は1件（一斉に送った場合）', c2);
  }

  // -------------------------------------------------------------------
  // 6. 承認と取り下げの同時実行（両方の順で）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 5);
    const ap = await createApplication(ev, users[5]);
    const r = await race(
      { user: host, sql: APPROVE, params: [ap, null] },
      { user: users[5], sql: RETRACT, params: [ap] },
    );
    check(r.blocked && r.a.ok && !r.b.ok && r.b.code === 'invalid_status',
      '承認が先なら、後の取り下げは断る（承認済みはキャンセルで扱う）', r);
    check((await statusOf(ap)) === 'approved', '承認が先：状態は approved');

    const ap2 = await createApplication(ev, users[6]);
    const r2 = await race(
      { user: users[6], sql: RETRACT, params: [ap2] },
      { user: host, sql: APPROVE, params: [ap2, null] },
    );
    check(r2.blocked && r2.a.ok && !r2.b.ok && r2.b.code === 'invalid_status',
      '取り下げが先なら、後の承認は断る', r2);
    check((await statusOf(ap2)) === 'retracted', '取り下げが先：状態は retracted');
    const c = await eventCounts(ev);
    check(c.approved === 1, '承認済みは1人', c);
  }

  // -------------------------------------------------------------------
  // 7. 承認の取り消しとキャンセルの同時実行（両方の順で）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 5);
    const ap = await createApplication(ev, users[7], true);
    const r = await race(
      { user: host, sql: REVOKE, params: [ap, 'other'] },
      { user: users[7], sql: CANCEL, params: [ap] },
    );
    check(r.blocked && r.a.ok && !r.b.ok && r.b.code === 'invalid_status',
      '取り消しが先なら、後のキャンセルは断る', r);
    check((await statusOf(ap)) === 'revoked', '取り消しが先：状態は revoked');

    const ap2 = await createApplication(ev, users[8], true);
    const r2 = await race(
      { user: users[8], sql: CANCEL, params: [ap2] },
      { user: host, sql: REVOKE, params: [ap2, 'other'] },
    );
    check(r2.blocked && r2.a.ok && !r2.b.ok && r2.b.code === 'invalid_status',
      'キャンセルが先なら、後の取り消しは断る', r2);
    check((await statusOf(ap2)) === 'cancelled', 'キャンセルが先：状態は cancelled');
  }

  // -------------------------------------------------------------------
  // 8. 承認と承認の取り消しの同時実行（承認が先なら、取り消しは承認の後に通る）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 5);
    const ap = await createApplication(ev, users[9]);
    const r = await race(
      { user: host, sql: APPROVE, params: [ap, null] },
      { user: host, sql: REVOKE, params: [ap, 'mistaken_approval'] },
    );
    check(r.blocked && r.a.ok && r.b.ok, '承認が確定した後なら、待っていた取り消しは通る', r);
    check((await statusOf(ap)) === 'revoked', '状態は revoked（承認 → 取り消しの順）');
  }

  // -------------------------------------------------------------------
  // 9. 回数の上限の直前の同時の申請（直近24時間に19件ある人が、別々の募集へ同時に申請）
  // -------------------------------------------------------------------
  {
    const user = users[10];
    for (let i = 0; i < 19; i += 1) {
      const ev = await createEvent(users[11], 5);
      await createApplication(ev, user);
    }
    const evA = await createEvent(users[11], 5);
    const evB = await createEvent(users[11], 5);
    const r = await race(
      { user, sql: APPLY, params: [evA] },
      { user, sql: APPLY, params: [evB] },
    );
    check(r.blocked && r.a.ok && !r.b.ok && r.b.code === 'rate_limited',
      '上限の直前の同時の申請は、1件だけ通り、上限（20件）を超えない', r);
    const { rows } = await admin.query(
      `select count(*)::int as n from public.event_participants where user_id = $1`,
      [user],
    );
    check(rows[0].n === 20, '申請は20件', rows[0]);
  }

  // -------------------------------------------------------------------
  // 10. ロックを待つ間に開催開始を過ぎた承認は断られる（5-0 の clock_timestamp()）
  // -------------------------------------------------------------------
  {
    const ev = await createEvent(host, 5, '3 seconds');
    const ap1 = await createApplication(ev, users[0]);
    const ap2 = await createApplication(ev, users[1]);
    const { rows } = await admin.query('select starts_at from public.events where id = $1', [ev]);
    const startsAt = new Date(rows[0].starts_at).getTime();
    const r = await race(
      {
        user: host,
        sql: APPROVE,
        params: [ap1, null],
        beforeCommit: async () => {
          const wait = startsAt - Date.now() + 500;
          if (wait > 0) await sleep(wait);
        },
      },
      { user: host, sql: APPROVE, params: [ap2, null] },
    );
    check(r.blocked && r.a.ok, '開始前の承認は通る（ロックを持ったまま開始時刻を過ぎる）', r);
    check(!r.b.ok && r.b.code === 'event_closed', 'ロックを待つ間に開始時刻を過ぎた承認は断る', r);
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
