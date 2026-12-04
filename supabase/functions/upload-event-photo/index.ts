// 募集の写真を置く Edge Function（docs/06 の7-1、docs/13 の PR 3 の後の写真の PR）
//
// 画面から multipart/form-data で受け取る：
//   event_id   募集の ID
//   consent    「写っている人の同意を得ています」のチェック（"true" のときだけ受け付ける）
//   photo      本体の JPEG（長い辺1600pxまで。縮小は画面で行う）
//   thumbnail  小さい版の JPEG（長い辺320pxまで。一覧のカード用。画面で作る）
//
// 処理：
//   1. 操作者を、検証済みの JWT（Authorization）から求める。引数で受け取らない（06の6-2）
//   2. 形式（JPEG）・大きさ（2MBまで、縦横の画素数）を確かめ、画像を描き直さずにメタデータ（EXIF など）を切り取る
//   3. 切り取ったファイルを service_role で Storage に置く（上書きしない）
//   4. add_event_photo（サーバー専用）で記録する。主催者本人か・開催前か・3枚まで・同意は DB が確かめる
//   5. 4 で断られたら、3 で置いたファイルを消す
//
// 秘密の値（service_role の鍵）は、Supabase が Edge Function に渡す環境変数だけから読む。画面には返さない。

import { isAllowedOrigin, parseAllowedOrigins } from '../_shared/cors.ts';
import { stripJpegMetadata } from './jpeg.ts';

const BUCKET = 'event-photos';
const MAX_FILE_BYTES = 2 * 1024 * 1024; // バケットの設定・event_photos の CHECK と同じ
const MAX_REQUEST_BYTES = 2 * MAX_FILE_BYTES + 64 * 1024; // 2枚と、ほかの項目の分
const MAX_PHOTO_SIDE = 1600; // event_photos の CHECK と同じ（06の4-20）
const MAX_THUMBNAIL_SIDE = 320;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

// DB が返す理由と、画面に返す状態
const DB_ERRORS: Record<string, number> = {
  auth_required: 401,
  not_allowed: 403,
  agreement_required: 403,
  profile_required: 403,
  event_not_found: 404,
  photo_not_allowed: 409,
  photo_limit: 409,
  photo_consent_required: 400,
  invalid_photo: 400,
};

// 呼べるサイト（CORS）。秘密情報 ALLOWED_ORIGINS で決める（開発用は local、本番用は https://volleiko.com）
const ALLOWED_ORIGINS = parseAllowedOrigins(Deno.env.get('ALLOWED_ORIGINS'));

// Origin のない呼び出し（ブラウザ以外）は CORS の対象外。Origin があれば、許したサイトのときだけ見出しを返す
function corsHeaders(origin: string | null): Record<string, string> {
  if (!origin) return {};
  return {
    'Access-Control-Allow-Origin': origin,
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    Vary: 'Origin',
  };
}

function json(status: number, body: Record<string, unknown>, cors: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, 'Content-Type': 'application/json' },
  });
}

function env(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`環境変数 ${name} がない`);
  return value;
}

const SUPABASE_URL = env('SUPABASE_URL');
const SERVICE_KEY = env('SUPABASE_SERVICE_ROLE_KEY');

function serviceHeaders(extra: Record<string, string> = {}): Record<string, string> {
  return { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, ...extra };
}

// 検証済みの JWT から操作者の ID を求める（Auth に問い合わせ、署名・期限・利用者の存在を確かめる）
async function userIdOf(req: Request): Promise<string | null> {
  const header = req.headers.get('Authorization') ?? '';
  const match = /^Bearer (.+)$/.exec(header);
  if (!match) return null;
  const res = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${match[1]}` },
  });
  if (!res.ok) return null;
  const user = await res.json().catch(() => null);
  const id = user && typeof user.id === 'string' ? user.id : null;
  return id && UUID.test(id) ? id : null;
}

async function readJpeg(
  value: FormDataEntryValue | null,
  maxSide: number,
): Promise<{ bytes: Uint8Array; width: number; height: number } | { error: string }> {
  if (!(value instanceof File)) return { error: 'missing_file' };
  if (value.size === 0 || value.size > MAX_FILE_BYTES) return { error: 'file_too_large' };
  const input = new Uint8Array(await value.arrayBuffer());
  const result = stripJpegMetadata(input);
  if (!result.ok) return { error: result.reason === 'not_jpeg' ? 'not_jpeg' : 'invalid_jpeg' };
  if (result.width > maxSide || result.height > maxSide) return { error: 'image_too_large' };
  return { bytes: result.bytes, width: result.width, height: result.height };
}

async function upload(path: string, bytes: Uint8Array): Promise<boolean> {
  const res = await fetch(`${SUPABASE_URL}/storage/v1/object/${BUCKET}/${path}`, {
    method: 'POST',
    headers: serviceHeaders({ 'Content-Type': 'image/jpeg', 'x-upsert': 'false' }),
    body: bytes,
  });
  await res.body?.cancel();
  return res.ok;
}

async function remove(paths: string[]): Promise<void> {
  const res = await fetch(`${SUPABASE_URL}/storage/v1/object/${BUCKET}`, {
    method: 'DELETE',
    headers: serviceHeaders({ 'Content-Type': 'application/json' }),
    body: JSON.stringify({ prefixes: paths }),
  });
  await res.body?.cancel();
  if (!res.ok) console.error('置いたファイルを消せなかった', res.status, paths);
}

async function handle(req: Request): Promise<Response> {
  const origin = req.headers.get('Origin');
  if (origin !== null && !isAllowedOrigin(origin, ALLOWED_ORIGINS)) {
    return json(403, { error: 'origin_not_allowed' });
  }
  const cors = corsHeaders(origin);
  const reply = (status: number, body: Record<string, unknown>) => json(status, body, cors);
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: cors });
  if (req.method !== 'POST') return reply(405, { error: 'method_not_allowed' });

  const userId = await userIdOf(req);
  if (!userId) return reply(401, { error: 'auth_required' });

  const length = Number(req.headers.get('Content-Length') ?? '');
  if (!Number.isFinite(length) || length <= 0) return reply(411, { error: 'length_required' });
  if (length > MAX_REQUEST_BYTES) return reply(413, { error: 'file_too_large' });
  if (!(req.headers.get('Content-Type') ?? '').startsWith('multipart/form-data')) {
    return reply(415, { error: 'invalid_request' });
  }

  let form: FormData;
  try {
    form = await req.formData();
  } catch {
    return reply(400, { error: 'invalid_request' });
  }

  const eventId = form.get('event_id');
  if (typeof eventId !== 'string' || !UUID.test(eventId)) return reply(400, { error: 'invalid_request' });
  if (form.get('consent') !== 'true') return reply(400, { error: 'photo_consent_required' });

  const photo = await readJpeg(form.get('photo'), MAX_PHOTO_SIDE);
  if ('error' in photo) return reply(photo.error === 'file_too_large' ? 413 : 400, { error: photo.error });
  const thumbnail = await readJpeg(form.get('thumbnail'), MAX_THUMBNAIL_SIDE);
  if ('error' in thumbnail) {
    return reply(thumbnail.error === 'file_too_large' ? 413 : 400, { error: thumbnail.error, field: 'thumbnail' });
  }

  // ファイルの名前（event_photos.id と同じ）。置き場所は DB の CHECK と同じ形
  const photoId = crypto.randomUUID();
  const photoPath = `${eventId}/${photoId}.jpg`;
  const thumbnailPath = `${eventId}/${photoId}_thumb.jpg`;

  // 先にファイルを置き、後で記録する。記録のない置き場所は Storage のポリシーで誰にも見えない（06の7-1）
  const placed: string[] = [];
  for (const [path, bytes] of [
    [photoPath, photo.bytes],
    [thumbnailPath, thumbnail.bytes],
  ] as const) {
    if (!(await upload(path, bytes))) {
      if (placed.length > 0) await remove(placed);
      return reply(500, { error: 'upload_failed' });
    }
    placed.push(path);
  }

  const rpc = await fetch(`${SUPABASE_URL}/rest/v1/rpc/add_event_photo`, {
    method: 'POST',
    headers: serviceHeaders({ 'Content-Type': 'application/json' }),
    body: JSON.stringify({
      p_host_id: userId,
      p_event_id: eventId,
      p_photo_id: photoId,
      p_byte_size: photo.bytes.length,
      p_width: photo.width,
      p_height: photo.height,
      p_thumbnail_byte_size: thumbnail.bytes.length,
      p_thumbnail_width: thumbnail.width,
      p_thumbnail_height: thumbnail.height,
      p_consent_confirmed: true,
    }),
  });
  const result = await rpc.json().catch(() => null);
  if (!rpc.ok) {
    await remove(placed);
    const reason = result && typeof result.message === 'string' ? result.message : '';
    if (reason in DB_ERRORS) return reply(DB_ERRORS[reason], { error: reason });
    console.error('add_event_photo が失敗', rpc.status);
    return reply(500, { error: 'record_failed' });
  }

  const row = Array.isArray(result) ? result[0] : null;
  return reply(201, {
    photo_id: row?.photo_id ?? photoId,
    storage_path: row?.storage_path ?? photoPath,
    thumbnail_path: row?.thumbnail_path ?? thumbnailPath,
  });
}

Deno.serve(async (req) => {
  try {
    return await handle(req);
  } catch (error) {
    console.error('upload-event-photo の失敗', error instanceof Error ? error.message : 'unknown');
    return json(500, { error: 'internal_error' });
  }
});
