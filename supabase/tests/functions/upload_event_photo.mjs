// 写真を置く Edge Function（upload-event-photo）の試験（docs/06 の7-1）
//
// GitHub Actions の「DB の試験」で、`supabase start` と `supabase functions serve` が動かす手元の環境に対して動かす。
// 秘密の値は使わない（手元の環境の鍵は `supabase status` が出す、試験用の決まった値）。
// 開発用・本番用のプロジェクトにはつながない。
//
// 必ず試すこと【2026-12-02 ユーザーの指示】：
// - 位置情報の入った JPEG から位置情報が消える（画像の部分は元のバイトのまま）
// - 他人の募集に写真を足せない
// - 4枚目は断る
// - JPEG 以外は断る
// - 利用者が add_event_photo を直接呼べない
//
// 使い方：node supabase/tests/functions/upload_event_photo.mjs

import { execFileSync } from 'node:child_process';
import { SECRETS, containsText, makeJpeg, pngBytes } from './jpeg_fixture.mjs';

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
const BUCKET = 'event-photos';
const FUNCTION_URL = `${API}/functions/v1/upload-event-photo`;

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

async function call(method, path, token, body) {
  const init = { method, headers: { apikey: ANON, Authorization: `Bearer ${token}` } };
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

function sqlValue(statement) {
  return execFileSync('psql', [DB_URL, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', statement], { encoding: 'utf8' }).trim();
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
  return { token: token.body.access_token, id: token.body.user.id };
}

async function rpc(name, token, args) {
  const res = await call('POST', `/rest/v1/rpc/${name}`, token, args);
  if (res.status >= 300) throw new Error(`${name} が失敗：${JSON.stringify(res.body)}`);
  return res.body;
}

async function createEvent(token) {
  const starts = new Date(Date.now() + 3 * 86400000);
  const ends = new Date(starts.getTime() + 2 * 3600000);
  return rpc('create_event', token, {
    p_client_request_id: crypto.randomUUID(),
    p_title: '写真の Edge Function の試験',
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

// Edge Function に送る（画面と同じ multipart/form-data）。consent: null で同意の項目を送らない
async function send(token, { eventId, consent = 'true', photo, thumbnail, photoType = 'image/jpeg' }) {
  const form = new FormData();
  if (eventId !== undefined) form.set('event_id', eventId);
  if (consent !== null) form.set('consent', consent);
  if (photo) form.set('photo', new Blob([photo], { type: photoType }), 'photo.jpg');
  if (thumbnail) form.set('thumbnail', new Blob([thumbnail], { type: 'image/jpeg' }), 'thumb.jpg');
  const headers = { apikey: ANON };
  if (token) headers.Authorization = `Bearer ${token}`;
  const res = await fetch(FUNCTION_URL, { method: 'POST', headers, body: form });
  const text = await res.text();
  let body;
  try {
    body = JSON.parse(text);
  } catch {
    body = text;
  }
  return { status: res.status, body };
}

async function download(path) {
  const res = await fetch(`${API}/storage/v1/object/${BUCKET}/${path}`, {
    headers: { apikey: ANON, Authorization: `Bearer ${SERVICE}` },
  });
  return res.ok ? new Uint8Array(await res.arrayBuffer()) : null;
}

async function storedNames(eventId) {
  const res = await call('POST', `/storage/v1/object/list/${BUCKET}`, SERVICE, { prefix: `${eventId}/`, limit: 100 });
  return Array.isArray(res.body) ? res.body.map((o) => o.name).sort() : [];
}

function photoCount(eventId) {
  return Number(sqlValue(`select count(*) from public.event_photos where event_id = '${eventId}'`));
}

// Edge Function が動き出すまで待つ（`supabase functions serve` は起動に時間がかかる）
async function waitForFunction() {
  for (let i = 0; i < 60; i += 1) {
    try {
      const res = await send(ANON, { eventId: crypto.randomUUID() });
      if (res.status === 401 && res.body && res.body.error === 'auth_required') return;
    } catch {
      // まだ動いていない
    }
    await new Promise((resolve) => setTimeout(resolve, 2000));
  }
  throw new Error('Edge Function が動き出さない');
}

async function main() {
  await waitForFunction();

  const host = await signup('photo-host@example.test');
  const other = await signup('photo-other@example.test');
  await rpc('save_profile', host.token, { p_nickname: 'しゃしん', p_experience_level: 'beginner' });
  await rpc('save_profile', other.token, { p_nickname: 'ほかのひと', p_experience_level: 'beginner' });
  const eventId = await createEvent(host.token);
  const otherEventId = await createEvent(other.token);

  const main1 = makeJpeg({ width: 1600, height: 1200, withMetadata: true });
  const thumb1 = makeJpeg({ width: 320, height: 240, withMetadata: true });

  // --- 位置情報が消える ---
  let res = await send(host.token, { eventId, photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 201 && typeof res.body.storage_path === 'string', '主催者は写真を載せられる', res);
  if (res.status === 201) {
    const stored = await download(res.body.storage_path);
    const storedThumb = await download(res.body.thumbnail_path);
    check(stored !== null && storedThumb !== null, '本体と小さい版が Storage に置かれる');
    if (stored && storedThumb) {
      check(
        Object.values(SECRETS).every((t) => !containsText(stored, t) && !containsText(storedThumb, t)),
        '置いたファイルに位置情報（EXIF の GPS）・XMP・IPTC・ICC・コメント・後ろのデータが残らない',
      );
      check(
        Buffer.from(stored).equals(Buffer.from(main1.clean)) && Buffer.from(storedThumb).equals(Buffer.from(thumb1.clean)),
        '画像の部分は描き直さず、元のバイトのまま（メタデータだけを切り取った）',
      );
      const row = sqlValue(
        `select byte_size || ',' || width || ',' || height || ',' || thumbnail_width || ',' || thumbnail_height
           from public.event_photos where id = '${res.body.photo_id}'`,
      );
      check(
        row === `${main1.clean.length},1600,1200,320,240`,
        '記録の大きさ・縦横は、切り取った後のファイルのもの',
        row,
      );
    }
  }

  // --- 他人の募集に写真を足せない ---
  const otherBefore = await storedNames(otherEventId);
  res = await send(host.token, { eventId: otherEventId, photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 404 && res.body.error === 'event_not_found', '他人の募集に写真を足せない', res);
  check(photoCount(otherEventId) === 0, '他人の募集に写真の記録ができない');
  check(
    JSON.stringify(await storedNames(otherEventId)) === JSON.stringify(otherBefore),
    '断ったときは、置いたファイルを消す（他人の募集の置き場所に残らない）',
  );
  res = await send(host.token, { eventId: crypto.randomUUID(), photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 404, 'ない募集には写真を足せない', res);

  // --- 確認：同意・ログイン・形式・大きさ ---
  res = await send(host.token, { eventId, consent: null, photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 400 && res.body.error === 'photo_consent_required', '同意のチェックがないと断る', res);
  res = await send(host.token, { eventId, consent: 'false', photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 400 && res.body.error === 'photo_consent_required', '同意が true でないと断る', res);
  res = await send(null, { eventId, photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 401, 'ログインしていないと断る', res);
  res = await send(ANON, { eventId, photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 401, '公開の鍵（利用者でない）では断る', res);
  res = await send(host.token, { eventId, photo: pngBytes(), thumbnail: thumb1.bytes, photoType: 'image/png' });
  check(res.status === 400 && res.body.error === 'not_jpeg', 'JPEG 以外（PNG）は断る', res);
  res = await send(host.token, { eventId, photo: pngBytes(), thumbnail: thumb1.bytes });
  check(res.status === 400 && res.body.error === 'not_jpeg', '形式を JPEG と偽った PNG も断る（中身で確かめる）', res);
  res = await send(host.token, { eventId, photo: main1.bytes, thumbnail: pngBytes() });
  check(res.status === 400 && res.body.error === 'not_jpeg', '小さい版も JPEG 以外は断る', res);
  res = await send(host.token, { eventId, photo: makeJpeg({ width: 1601, height: 1200 }).bytes, thumbnail: thumb1.bytes });
  check(res.status === 400 && res.body.error === 'image_too_large', '長い辺が1600pxを超える写真は断る', res);
  res = await send(host.token, { eventId, photo: main1.bytes, thumbnail: makeJpeg({ width: 321, height: 240 }).bytes });
  check(res.status === 400 && res.body.error === 'image_too_large', '長い辺が320pxを超える小さい版は断る', res);
  const big = new Uint8Array(2 * 1024 * 1024 + 1);
  big.set(main1.bytes);
  res = await send(host.token, { eventId, photo: big, thumbnail: thumb1.bytes });
  check(res.status === 413, '2MBを超えるファイルは断る', res);
  res = await send(host.token, { eventId, thumbnail: thumb1.bytes });
  check(res.status === 400, '本体がないと断る', res);
  res = await send(host.token, { eventId, photo: main1.bytes });
  check(res.status === 400, '小さい版がないと断る', res);
  check(photoCount(eventId) === 1, '断った送信では写真の記録が増えない');
  check((await storedNames(eventId)).length === 2, '断った送信ではファイルが残らない');

  // --- 4枚目は断る ---
  for (const n of [2, 3]) {
    res = await send(host.token, { eventId, photo: main1.bytes, thumbnail: thumb1.bytes });
    check(res.status === 201, `${n}枚目は載せられる`, res);
  }
  res = await send(host.token, { eventId, photo: main1.bytes, thumbnail: thumb1.bytes });
  check(res.status === 409 && res.body.error === 'photo_limit', '4枚目は断る', res);
  check(photoCount(eventId) === 3, '写真の記録は3枚のまま');
  check((await storedNames(eventId)).length === 6, '4枚目のファイルは残らない（本体と小さい版の3組だけ）');

  // --- 呼べるサイト（CORS。試験では ALLOWED_ORIGINS=local） ---
  // 手元の環境では入口（kong）が CORS の見出しを付けるため、見出しは開発用プロジェクトで確かめる。ここでは通るか・断るかだけ
  let byOrigin = await fetch(FUNCTION_URL, {
    method: 'POST',
    headers: { Origin: 'http://localhost:5173', apikey: ANON, Authorization: `Bearer ${host.token}` },
  });
  check(byOrigin.status !== 403, '開発中は localhost から呼べる（サイトでは断らない）', byOrigin.status);
  byOrigin = await fetch(FUNCTION_URL, {
    method: 'POST',
    headers: { Origin: 'https://evil.example', apikey: ANON, Authorization: `Bearer ${host.token}` },
  });
  const denied = await byOrigin.json().catch(() => null);
  check(byOrigin.status === 403 && denied?.error === 'origin_not_allowed', '許していないサイトからは断る', byOrigin.status);

  // --- 利用者が add_event_photo を直接呼べない ---
  const direct = {
    p_host_id: host.id,
    p_event_id: otherEventId,
    p_photo_id: crypto.randomUUID(),
    p_byte_size: 100,
    p_width: 100,
    p_height: 100,
    p_thumbnail_byte_size: 100,
    p_thumbnail_width: 10,
    p_thumbnail_height: 10,
    p_consent_confirmed: true,
  };
  res = await call('POST', '/rest/v1/rpc/add_event_photo', other.token, { ...direct, p_host_id: other.id });
  check(res.status >= 400, '主催者本人も add_event_photo を直接呼べない（ファイルを確かめずに記録できない）', res);
  res = await call('POST', '/rest/v1/rpc/add_event_photo', host.token, direct);
  check(res.status >= 400, '利用者は、ほかの人の ID を渡して add_event_photo を呼べない', res);
  res = await call('POST', '/rest/v1/rpc/add_event_photo', ANON, direct);
  check(res.status >= 400, '未ログインは add_event_photo を呼べない', res);
  check(photoCount(otherEventId) === 0, '直接呼んでも写真の記録はできない');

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
