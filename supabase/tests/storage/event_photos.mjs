// 募集の写真の Storage の検証（docs/06 の12-1 の#6、7-1。docs/13 の PR 3）
//
// GitHub Actions の「DB の試験」で、`supabase start` が動かす手元の Storage・認証・Data API に対して動かす
// 【2026-12-02 ユーザーの決定：#6 は Actions の手元の環境で確かめる】。
// 秘密の値は使わない（手元の環境の鍵は `supabase status` が出す、試験用の決まった値）。
// 開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - 利用者（主催者を含む）は、ファイルを置けない・上書きできない・消せない・アップロード用の期限付きURLを作れない
// - 見られる募集の写真は、未ログインも期限付きURLを作って読める。公開URLでは読めない
// - 中止・非表示の募集の写真は、見られない人には期限付きURLを作れず、直接も読めない
// - 一覧は、見られる募集の写真の置き場所だけが見える（2026-12-02 の決定 A で受け入れた動き）
// - バケットの形式（JPEG だけ）と容量（2MBまで）の制限
// - Data API：未ログインは表を読めず、private の関数を呼べない。利用者は add_event_photo を直接呼べない
//
// 使い方：node supabase/tests/storage/event_photos.mjs（`supabase start` の後）

import { execFileSync } from 'node:child_process';

const status = JSON.parse(
  execFileSync('npx', ['supabase', 'status', '-o', 'json'], { encoding: 'utf8', shell: process.platform === 'win32' }),
);
const API = status.API_URL;
const DB_URL = status.DB_URL;
// JWT の形の鍵（anon・service_role）を使う。Storage は Authorization の JWT でロールを決めるため
const ANON = status.ANON_KEY;
const SERVICE = status.SERVICE_ROLE_KEY;
if (!API || !ANON || !SERVICE || !DB_URL) {
  console.log(`not ok - supabase status の出力に必要な値がない：${Object.keys(status).join(', ')}`);
  process.exit(1);
}
const BUCKET = 'event-photos';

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

function headers(token, extra = {}) {
  return { apikey: ANON, Authorization: `Bearer ${token}`, ...extra };
}

async function call(method, path, token, body, extra = {}) {
  const init = { method, headers: headers(token, extra) };
  if (body !== undefined) {
    if (body instanceof Uint8Array) {
      init.body = body;
    } else {
      init.body = JSON.stringify(body);
      init.headers['Content-Type'] = 'application/json';
    }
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
  execFileSync('psql', [DB_URL, '-v', 'ON_ERROR_STOP=1', '-q', '-c', statement], { stdio: 'pipe' });
}

function sqlValue(statement) {
  return execFileSync('psql', [DB_URL, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', statement], { encoding: 'utf8' }).trim();
}

// JPEG のファイルの先頭と終わりだけを持つ、小さな中身（Storage は中身を描画しない）
function jpeg(size = 64) {
  const bytes = new Uint8Array(size);
  bytes.set([0xff, 0xd8, 0xff, 0xe0], 0);
  bytes.set([0xff, 0xd9], size - 2);
  return bytes;
}

async function signup(email) {
  const created = await call('POST', '/auth/v1/admin/users', SERVICE, {
    email,
    password: 'test-password-0001',
    email_confirm: true,
    user_metadata: {
      birthdate: '1990-01-01',
      agreements: { terms: '2026-12-01', privacy: '2026-12-01', message_review: '2026-12-01' },
    },
  });
  if (created.status !== 200) throw new Error(`利用者を作れない：${JSON.stringify(created.body)}`);
  const token = await call('POST', '/auth/v1/token?grant_type=password', ANON, {
    email,
    password: 'test-password-0001',
  });
  if (token.status !== 200) throw new Error(`ログインできない：${JSON.stringify(token.body)}`);
  return token.body.access_token;
}

async function rpc(name, token, args) {
  const res = await call('POST', `/rest/v1/rpc/${name}`, token, args);
  if (res.status >= 300) throw new Error(`${name} が失敗：${JSON.stringify(res.body)}`);
  return res.body;
}

async function createEvent(token, daysAhead) {
  const starts = new Date(Date.now() + daysAhead * 86400000);
  const ends = new Date(starts.getTime() + 2 * 3600000);
  return rpc('create_event', token, {
    p_client_request_id: crypto.randomUUID(),
    p_title: '写真の試験',
    p_starts_at: starts.toISOString(),
    p_ends_at: ends.toISOString(),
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

// JWT の sub（利用者の ID）
function subOf(token) {
  return JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString('utf8')).sub;
}

// ファイルを置き、写真の行を作る（Edge Function の代わりに service_role で。add_event_photo はサーバー専用）
async function addPhoto(hostToken, eventId) {
  const photoId = crypto.randomUUID();
  for (const path of [`${eventId}/${photoId}.jpg`, `${eventId}/${photoId}_thumb.jpg`]) {
    const up = await call('POST', `/storage/v1/object/${BUCKET}/${path}`, SERVICE, jpeg(), {
      'Content-Type': 'image/jpeg',
    });
    if (up.status !== 200) throw new Error(`service_role で置けない：${JSON.stringify(up.body)}`);
  }
  const [row] = await rpc('add_event_photo', SERVICE, {
    p_host_id: subOf(hostToken),
    p_event_id: eventId,
    p_photo_id: photoId,
    p_byte_size: 64,
    p_width: 100,
    p_height: 100,
    p_thumbnail_byte_size: 64,
    p_thumbnail_width: 32,
    p_thumbnail_height: 32,
    p_consent_confirmed: true,
  });
  return row;
}

async function sign(token, path) {
  return call('POST', `/storage/v1/object/sign/${BUCKET}/${path}`, token, { expiresIn: 60 });
}

async function exists(path) {
  const res = await call('POST', `/storage/v1/object/info/${BUCKET}/${path}`, SERVICE).catch(() => null);
  if (res && res.status === 200) return true;
  const dl = await call('GET', `/storage/v1/object/${BUCKET}/${path}`, SERVICE);
  return dl.status === 200;
}

async function listNames(token, prefix) {
  const res = await call('POST', `/storage/v1/object/list/${BUCKET}`, token, { prefix, limit: 100 });
  return { status: res.status, names: Array.isArray(res.body) ? res.body.map((o) => o.name).sort() : res.body };
}

async function main() {
  const host = await signup('host@example.test');
  const other = await signup('other@example.test');
  await rpc('save_profile', host, { p_nickname: 'ほすと', p_experience_level: 'beginner' });
  await rpc('save_profile', other, { p_nickname: 'ほか', p_experience_level: 'beginner' });

  const openEvent = await createEvent(host, 3);
  const cancelledEvent = await createEvent(host, 4);
  const hiddenEvent = await createEvent(host, 5);
  const openPhoto = await addPhoto(host, openEvent);
  const cancelledPhoto = await addPhoto(host, cancelledEvent);
  const hiddenPhoto = await addPhoto(host, hiddenEvent);
  await rpc('cancel_event', host, { p_event_id: cancelledEvent });
  // 管理者の非表示（admin_hide_event は PR 8）の代わりに、DB で直接設定する
  sql(`update public.events set hidden_at = now(), status = 'cancelled', cancelled_at = now() where id = '${hiddenEvent}'`);

  // --- 利用者はファイルを置けない・上書きできない・消せない（#6：操作の種類による制限） ---
  const own = `${openEvent}/${crypto.randomUUID()}.jpg`;
  let res = await call('POST', `/storage/v1/object/${BUCKET}/${own}`, host, jpeg(), { 'Content-Type': 'image/jpeg' });
  check(res.status >= 400, '主催者も、自分の募集の置き場所にファイルを直接置けない', res);
  check(!(await exists(own)), '直接置こうとしたファイルは残らない');

  res = await call('POST', `/storage/v1/object/${BUCKET}/${openPhoto.storage_path}`, host, jpeg(128), {
    'Content-Type': 'image/jpeg',
    'x-upsert': 'true',
  });
  check(res.status >= 400, '主催者も、置いた写真を上書き（upsert）できない', res);
  res = await call('PUT', `/storage/v1/object/${BUCKET}/${openPhoto.storage_path}`, host, jpeg(128), {
    'Content-Type': 'image/jpeg',
  });
  check(res.status >= 400, '主催者も、置いた写真を上書き（PUT）できない', res);

  res = await call('POST', `/storage/v1/object/upload/sign/${BUCKET}/${own}`, host);
  check(res.status >= 400, '主催者も、アップロード用の期限付きURLを作れない（#6）', res);
  res = await call('POST', `/storage/v1/object/upload/sign/${BUCKET}/${own}`, ANON);
  check(res.status >= 400, '未ログインは、アップロード用の期限付きURLを作れない', res);

  await call('DELETE', `/storage/v1/object/${BUCKET}/${openPhoto.storage_path}`, other);
  check(await exists(openPhoto.storage_path), 'ほかの人は、他人の写真を消せない');
  await call('DELETE', `/storage/v1/object/${BUCKET}`, other, { prefixes: [openPhoto.thumbnail_path] });
  check(await exists(openPhoto.thumbnail_path), 'ほかの人は、他人の写真をまとめて消す操作でも消せない');
  await call('DELETE', `/storage/v1/object/${BUCKET}/${openPhoto.storage_path}`, host);
  check(await exists(openPhoto.storage_path), '主催者も、写真のファイルを直接消せない（記録と食い違わないため）');
  await call('DELETE', `/storage/v1/object/${BUCKET}/${openPhoto.storage_path}`, ANON);
  check(await exists(openPhoto.storage_path), '未ログインは写真を消せない');

  res = await call('POST', `/storage/v1/object/move`, host, {
    bucketId: BUCKET,
    sourceKey: openPhoto.storage_path,
    destinationKey: `${openEvent}/moved.jpg`,
  });
  check(res.status >= 400 && (await exists(openPhoto.storage_path)), '主催者も、写真を移せない', res);

  // --- 見られる募集の写真：期限付きURLで読める ---
  res = await sign(ANON, openPhoto.storage_path);
  check(res.status === 200 && typeof res.body.signedURL === 'string', '未ログインも、受付中の募集の写真の期限付きURLを作れる', res);
  if (res.status === 200) {
    const dl = await fetch(`${API}/storage/v1${res.body.signedURL}`);
    check(dl.status === 200, '期限付きURLで写真を読める', dl.status);
  }
  res = await sign(other, openPhoto.thumbnail_path);
  check(res.status === 200, 'ログイン済みのほかの人も、受付中の募集の小さい版の期限付きURLを作れる', res);

  res = await call('GET', `/storage/v1/object/public/${BUCKET}/${openPhoto.storage_path}`, ANON);
  check(res.status >= 400, '非公開のバケットのため、公開URLでは読めない', res);

  // --- 見られない募集の写真：URL を作れず、直接も読めない ---
  for (const [label, path] of [
    ['中止', cancelledPhoto.storage_path],
    ['非表示', hiddenPhoto.storage_path],
  ]) {
    res = await sign(ANON, path);
    check(res.status >= 400, `未ログインは、${label}の募集の写真の期限付きURLを作れない`, res);
    res = await sign(other, path);
    check(res.status >= 400, `申請していない人は、${label}の募集の写真の期限付きURLを作れない`, res);
    res = await call('GET', `/storage/v1/object/authenticated/${BUCKET}/${path}`, other);
    check(res.status >= 400, `申請していない人は、${label}の募集の写真を URL なしで直接読めない`, res.status);
  }
  res = await sign(host, cancelledPhoto.storage_path);
  check(res.status === 200, '主催者は、中止した自分の募集の写真の期限付きURLを作れる', res);
  res = await sign(host, hiddenPhoto.storage_path);
  check(res.status >= 400, '主催者も、非表示の募集の写真の期限付きURLは作れない', res);

  // 記録（event_photos）にないファイルは、置き場所が見られる募集の中でも見られない
  const stray = `${openEvent}/${crypto.randomUUID()}.jpg`;
  await call('POST', `/storage/v1/object/${BUCKET}/${stray}`, SERVICE, jpeg(), { 'Content-Type': 'image/jpeg' });
  res = await sign(ANON, stray);
  check(res.status >= 400, '記録にないファイルは、見られる募集の置き場所でも期限付きURLを作れない', res);

  // --- 一覧：見られる募集の写真の置き場所だけ（2026-12-02 の決定 A） ---
  let listed = await listNames(ANON, `${openEvent}/`);
  check(
    JSON.stringify(listed.names) ===
      JSON.stringify(
        [openPhoto.storage_path, openPhoto.thumbnail_path].map((p) => p.split('/')[1]).sort(),
      ),
    '一覧で見えるのは、見られる募集の、記録にある写真だけ（記録にないファイルは見えない）',
    listed,
  );
  listed = await listNames(ANON, `${cancelledEvent}/`);
  check(Array.isArray(listed.names) && listed.names.length === 0, '中止の募集の写真は、一覧に出ない', listed);
  listed = await listNames(other, `${hiddenEvent}/`);
  check(Array.isArray(listed.names) && listed.names.length === 0, '非表示の募集の写真は、一覧に出ない', listed);
  listed = await listNames(ANON, '');
  check(
    Array.isArray(listed.names) && listed.names.length === 1 && listed.names[0] === openEvent,
    'バケットの一番上の一覧には、見られる募集のフォルダだけが出る',
    listed,
  );

  // --- バケットの制限（形式・容量） ---
  res = await call('POST', `/storage/v1/object/${BUCKET}/${openEvent}/x.png`, SERVICE, jpeg(), {
    'Content-Type': 'image/png',
  });
  check(res.status >= 400, 'JPEG でないファイルは、バケットの設定で断る', res);
  res = await call('POST', `/storage/v1/object/${BUCKET}/${openEvent}/big.jpg`, SERVICE, jpeg(2 * 1024 * 1024 + 1), {
    'Content-Type': 'image/jpeg',
  });
  check(res.status >= 400, '2MB を超えるファイルは、バケットの設定で断る', res);

  // --- Data API（docs/13 の3章の冒頭。PR 2 で確認できなかった項目） ---
  res = await call('GET', '/rest/v1/events?select=id', ANON);
  check(res.status >= 400, '未ログインは Data API で events を読めない', res);
  res = await call('GET', '/rest/v1/event_locations?select=address', ANON);
  check(res.status >= 400, '未ログインは Data API で住所を読めない', res);
  res = await call('GET', '/rest/v1/event_locations?select=address', other);
  check(Array.isArray(res.body) && res.body.length === 0, 'ほかの人は Data API で他人の住所を読めない', res);
  res = await call('POST', '/rest/v1/rpc/list_events', ANON, {});
  check(res.status === 200 && Array.isArray(res.body), '未ログインも Data API で list_events を呼べる', res);
  res = await call('POST', '/rest/v1/rpc/get_event', ANON, { p_event_id: openEvent });
  check(res.status === 200 && res.body.length === 1, '未ログインも Data API で get_event を呼べる', res);
  res = await call('POST', '/rest/v1/rpc/list_events', ANON, {}, { 'Content-Profile': 'private' });
  check(res.status >= 400, 'private のスキーマは Data API に出ていない（private の関数を呼べない）', res);
  res = await call('POST', '/rest/v1/rpc/can_view_event_photo', ANON, { p_object_name: openPhoto.storage_path });
  check(res.status >= 400, 'Storage の判定関数は Data API から呼べない', res);
  res = await call('POST', '/rest/v1/rpc/create_event', ANON, {});
  check(res.status >= 400, '未ログインは Data API で募集を作れない', res);
  // add_event_photo はサーバー専用（Edge Function だけが service_role で呼ぶ）
  const before = sqlValue(`select count(*) from public.event_photos where event_id = '${openEvent}'`);
  const direct = {
    p_host_id: subOf(host),
    p_event_id: openEvent,
    p_photo_id: crypto.randomUUID(),
    p_byte_size: 64,
    p_width: 100,
    p_height: 100,
    p_thumbnail_byte_size: 64,
    p_thumbnail_width: 32,
    p_thumbnail_height: 32,
    p_consent_confirmed: true,
  };
  res = await call('POST', '/rest/v1/rpc/add_event_photo', host, direct);
  check(res.status >= 400, '主催者は Data API で add_event_photo を直接呼べない', res);
  res = await call('POST', '/rest/v1/rpc/add_event_photo', ANON, direct);
  check(res.status >= 400, '未ログインは Data API で add_event_photo を呼べない', res);
  check(
    sqlValue(`select count(*) from public.event_photos where event_id = '${openEvent}'`) === before,
    '直接呼んでも写真の記録は増えない',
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
