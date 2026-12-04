// 退会の Edge Function（withdraw-account）と保守の Edge Function（run-maintenance）の試験（docs/13 の PR 9）
//
// GitHub Actions の「DB の試験」で、`supabase start` と `supabase functions serve` が動かす手元の環境に対して動かす。
// 秘密の値は使わない（手元の環境の鍵は `supabase status` が出す試験用の値。保守の合言葉は serve.env の試験用の値）。
//
// 必ず試すこと：
// - パスワードの再入力がないと断る。合わないと断る（ほかの人のパスワードでも断る：本人以外は退会させられない）
// - 開催前の募集がある主催者は断る。停止中の人は断る
// - 退会すると、写真のファイル・認証アカウント・プロフィールが残らず、users は withdrawn で残る
// - 保守：合言葉がないと断る。止まった退会を続けて終える。置いてから1時間以内の記録のないファイルは消さず、過ぎたものは消す
//
// 使い方：node supabase/tests/functions/withdraw_account.mjs

import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { makeJpeg } from './jpeg_fixture.mjs';

const status = JSON.parse(
  execFileSync('npx', ['supabase', 'status', '-o', 'json'], { encoding: 'utf8', shell: process.platform === 'win32' }),
);
const API = status.API_URL;
const DB_URL = status.DB_URL;
const ANON = status.ANON_KEY;
const SERVICE = status.SERVICE_ROLE_KEY;
if (!API || !ANON || !SERVICE || !DB_URL) {
  console.log(`not ok - supabase status の出力に必要な値がない：${Object.keys(status).join(', ')}`);
  process.exit(1);
}
const MAINTENANCE_TOKEN = /^MAINTENANCE_TOKEN=(.+)$/m.exec(
  readFileSync(new URL('./serve.env', import.meta.url), 'utf8'),
)?.[1];
const BUCKET = 'event-photos';
const PASSWORD = 'test-password-0001';

let failures = 0;
let count = 0;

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

async function call(method, path, token, body, extraHeaders = {}) {
  const init = { method, headers: { apikey: ANON, ...extraHeaders } };
  if (token) init.headers.Authorization = `Bearer ${token}`;
  if (body !== undefined) {
    init.body = JSON.stringify(body);
    init.headers['Content-Type'] = 'application/json';
  }
  const res = await fetch(`${API}${path}`, init);
  const text = await res.text();
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    json = text;
  }
  return { status: res.status, body: json };
}

function sql(statement) {
  return execFileSync('psql', [DB_URL, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', statement], { encoding: 'utf8' }).trim();
}

let seq = 0;
async function signup(nickname) {
  seq += 1;
  const email = `withdraw-${seq}-${Date.now()}@example.test`;
  const created = await call('POST', '/auth/v1/admin/users', SERVICE, {
    email,
    password: PASSWORD,
    email_confirm: true,
    user_metadata: {
      birthdate: '1990-01-01',
      agreements: { terms: '2026-12-01', privacy: '2026-12-01', message_review: '2026-12-01' },
    },
  });
  if (created.status !== 200) throw new Error(`利用者を作れない：${JSON.stringify(created.body)}`);
  const user = await login(email, PASSWORD);
  if (!user) throw new Error('ログインできない');
  await rpc('save_profile', user.token, { p_nickname: nickname, p_experience_level: 'beginner' });
  return { ...user, email };
}

async function login(email, password) {
  const res = await call('POST', '/auth/v1/token?grant_type=password', null, { email, password });
  return res.status === 200 ? { token: res.body.access_token, id: res.body.user.id } : null;
}

async function rpc(name, token, args) {
  const res = await call('POST', `/rest/v1/rpc/${name}`, token, args);
  if (res.status >= 300) throw new Error(`${name} が失敗：${JSON.stringify(res.body)}`);
  return res.body;
}

async function createEvent(token) {
  const starts = new Date(Date.now() + 3 * 86400000);
  return rpc('create_event', token, {
    p_client_request_id: crypto.randomUUID(),
    p_title: '退会の試験',
    p_starts_at: starts.toISOString(),
    p_ends_at: new Date(starts.getTime() + 2 * 3600000).toISOString(),
    p_municipality: 'nagoya',
    p_ward: 'naka',
    p_target_levels: ['beginner'],
    p_kind: null,
    p_description: null,
    p_belongings: null,
    p_capacity: 5,
    p_fee: 0,
    p_website_url: null,
    p_venue_name: null,
    p_address: '名古屋市中区 1-1',
    p_note: null,
  });
}

// 写真の Edge Function で写真を1枚載せる
async function addPhoto(token, eventId) {
  const form = new FormData();
  form.set('event_id', eventId);
  form.set('consent', 'true');
  form.set('photo', new Blob([makeJpeg({ width: 160, height: 120 }).bytes], { type: 'image/jpeg' }), 'p.jpg');
  form.set('thumbnail', new Blob([makeJpeg({ width: 32, height: 24 }).bytes], { type: 'image/jpeg' }), 't.jpg');
  const res = await fetch(`${API}/functions/v1/upload-event-photo`, {
    method: 'POST',
    headers: { apikey: ANON, Authorization: `Bearer ${token}` },
    body: form,
  });
  if (res.status !== 201) throw new Error(`写真を載せられない：${res.status} ${await res.text()}`);
  await res.body?.cancel();
}

// 終わった募集にする（主催者が退会できるように。開始は過去・24時間以内の長さ）
function endEvent(eventId) {
  sql(`update public.events set starts_at = now() - interval '3 days', ends_at = now() - interval '3 days' + interval '2 hours'
       where id = '${eventId}'`);
}

async function storedNames(eventId) {
  const res = await call('POST', `/storage/v1/object/list/${BUCKET}`, SERVICE, { prefix: `${eventId}/`, limit: 100 });
  return Array.isArray(res.body) ? res.body.map((o) => o.name) : [];
}

function withdraw(token, body, headers = {}) {
  return call('POST', '/functions/v1/withdraw-account', token, body, headers);
}

function maintenance(headers = {}) {
  return call('POST', '/functions/v1/run-maintenance', null, undefined, headers);
}

async function waitForFunctions() {
  for (let i = 0; i < 60; i += 1) {
    try {
      const res = await withdraw(ANON, { password: 'x' });
      if (res.status === 401) return;
    } catch {
      // まだ動いていない
    }
    await new Promise((resolve) => setTimeout(resolve, 2000));
  }
  throw new Error('Edge Function が動き出さない');
}

async function main() {
  await waitForFunctions();

  // --- 断る場合 ---
  const p = await signup('たいかい');
  const q = await signup('ほかのひと');
  let res = await withdraw(null, { password: PASSWORD });
  check(res.status === 401, 'ログインしていないと断る', res);
  res = await withdraw(p.token, {});
  check(res.status === 400 && res.body.error === 'invalid_request', 'パスワードの再入力がないと断る', res);
  res = await withdraw(p.token, { password: 'wrong-password-0001' });
  check(res.status === 401 && res.body.error === 'wrong_password', 'パスワードが合わないと断る', res);
  res = await withdraw(p.token, { password: PASSWORD, p_user_id: q.id });
  check(res.status === 200, '本人のパスワードで退会できる（対象の ID を送っても無視する）', res);
  check(
    sql(`select status from public.users where id = '${q.id}'`) === 'active',
    '対象の ID を送っても、ほかの人は退会しない（本人だけが対象）',
  );
  res = await withdraw(q.token, { password: 'test-password-9999' });
  check(res.status === 401 && res.body.error === 'wrong_password', 'ほかの人のパスワードでは退会できない', res);
  check(sql(`select status from public.users where id = '${p.id}'`) === 'withdrawn', '退会した本人は withdrawn');
  check((await login(p.email, PASSWORD)) === null, '退会した人はログインできない（認証アカウントがない）');

  const host = await signup('しゅさい');
  const ev = await createEvent(host.token);
  const sessions = () => sql(`select count(*) from auth.sessions where user_id = '${host.id}'`);
  const sessionsBefore = sessions();
  res = await withdraw(host.token, { password: PASSWORD });
  check(res.status === 409 && res.body.error === 'hosting_upcoming_events', '開催前の募集がある主催者は断る', res);
  check(sessions() === sessionsBefore, 'パスワードの確認で作ったログインは、確認の直後に取り消す（セッションが増えない）', {
    before: sessionsBefore,
    after: sessions(),
  });
  const stillLoggedIn = await call('POST', '/rest/v1/rpc/has_hosted_events', host.token, {});
  check(stillLoggedIn.status === 200, '画面のログインは取り消さない', stillLoggedIn);

  const s = await signup('ていし');
  // 停止の措置も残す（点検の status_action_mismatch に掛からない、実際と同じ形。docs/13 の3-6）
  sql(`update public.users set status = 'suspended' where id = '${s.id}';
    insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, reason_note)
    values ('${host.id}', '${s.id}', 'suspend', 'other', '試験')`);
  res = await withdraw(s.token, { password: PASSWORD });
  check(res.status === 403 && res.body.error === 'not_allowed', '停止中の人は断る（問い合わせで受け付ける）', res);

  // --- 写真のある主催者の退会 ---
  await addPhoto(host.token, ev);
  endEvent(ev);
  check((await storedNames(ev)).length === 2, '（準備）写真のファイルがある');
  res = await withdraw(host.token, { password: PASSWORD });
  check(res.status === 200 && res.body.status === 'withdrawn', '終わった募集だけの主催者は退会できる', res);
  check((await storedNames(ev)).length === 0, '退会後に写真のファイルが残らない');
  check(
    sql(`select count(*) from auth.users where id = '${host.id}'`) === '0'
      && sql(`select status from public.users where id = '${host.id}'`) === 'withdrawn',
    '認証アカウントが消え、users は withdrawn で残る',
  );
  check(
    sql(`select (select count(*) from public.profiles where user_id = '${host.id}')
          + (select count(*) from private.user_birthdates where user_id = '${host.id}')
          + (select count(*) from public.event_locations where event_id = '${ev}')
          + (select count(*) from public.event_photos where event_id = '${ev}')`) === '0',
    'プロフィール・生年月日・住所・写真の記録が残らない',
  );

  // --- 保守 ---
  res = await maintenance();
  check(res.status === 401, '保守：合言葉がないと断る', res);
  res = await maintenance({ 'x-maintenance-token': 'wrong-token-00000000000000000000000' });
  check(res.status === 401, '保守：合言葉が違うと断る', res);
  res = await maintenance({ 'x-maintenance-token': MAINTENANCE_TOKEN, Origin: 'http://localhost:5173' });
  check(res.status === 403, '保守：ブラウザ（Origin あり）からは断る', res);

  // 止まった退会（運営者の受付の後）と、記録のないファイル
  const stalled = await signup('とまった');
  const stalledEvent = await createEvent(stalled.token);
  await addPhoto(stalled.token, stalledEvent);
  endEvent(stalledEvent);
  sql(`select private.start_withdrawal_by_operator('${stalled.id}')`);
  const other = await signup('のこる');
  const otherEvent = await createEvent(other.token);
  const fresh = `${otherEvent}/${crypto.randomUUID()}.jpg`;
  const old = `${otherEvent}/${crypto.randomUUID()}.jpg`;
  for (const path of [fresh, old]) {
    const put = await fetch(`${API}/storage/v1/object/${BUCKET}/${path}`, {
      method: 'POST',
      headers: { apikey: SERVICE, Authorization: `Bearer ${SERVICE}`, 'Content-Type': 'image/jpeg' },
      body: makeJpeg({ width: 16, height: 16 }).bytes,
    });
    if (!put.ok) throw new Error(`ファイルを置けない：${put.status}`);
    await put.body?.cancel();
  }
  sql(`update storage.objects set created_at = now() - interval '2 hours' where bucket_id = '${BUCKET}' and name = '${old}'`);

  res = await maintenance({ 'x-maintenance-token': MAINTENANCE_TOKEN });
  check(res.status === 200 && res.body.withdrawals?.failed?.length === 0, '保守：動く', res);
  check(sql(`select status from public.users where id = '${stalled.id}'`) === 'withdrawn', '保守：止まった退会を終える');
  check((await storedNames(stalledEvent)).length === 0, '保守：止まった退会の写真のファイルを消す');
  const remaining = (await storedNames(otherEvent)).map((n) => `${otherEvent}/${n}`);
  check(
    remaining.includes(fresh) && !remaining.includes(old),
    '保守：置いて1時間以内の記録のないファイルは消さず、過ぎたものは消す',
    remaining,
  );

  console.log(`1..${count}`);
  if (failures > 0) {
    console.log(`# ${failures} 件が失敗`);
    process.exit(1);
  }
  console.log(`# ${count} 件すべて成功`);
}

main().catch((error) => {
  console.log(`not ok - 準備で失敗：${error.message}`);
  process.exit(1);
});
