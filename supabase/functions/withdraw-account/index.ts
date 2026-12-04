// 退会の Edge Function（CND-08、docs/06 の5-8・14-5、docs/11 の3-4）
//
// 画面から JSON で受け取る：{ "password": "<今のパスワード>" }
//
// 処理：
//   1. 操作者を、検証済みの JWT（Authorization）から求める。対象の ID を受け取らない（06の6-2）
//   2. パスワードの再入力を、Auth のパスワードでのログインで確かめる（DB-26）。合わなければ wrong_password
//   3. request_withdrawal（サーバー専用）で段階1を行う。開催前の募集を主催していれば hosting_upcoming_events、
//      利用停止中・管理者は not_allowed（停止中は問い合わせで運営者が受け付ける。M-06）
//   4. 写真のファイルを消し、認証アカウントを消して退会を終える（_shared/withdrawal.ts）。
//      ここで失敗しても段階1は終わっているため withdrawing を返し、運営者が run-maintenance で続ける（DB-25）
//
// 秘密の値（service_role の鍵）は、Supabase が Edge Function に渡す環境変数だけから読む。画面には返さない。

import { isAllowedOrigin, parseAllowedOrigins } from '../_shared/cors.ts';
import { finishWithdrawal, rpc, type Service } from '../_shared/withdrawal.ts';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const MAX_REQUEST_BYTES = 4096;

// DB が返す理由と、画面に返す状態
const DB_ERRORS: Record<string, number> = {
  not_allowed: 403,
  hosting_upcoming_events: 409,
};

const ALLOWED_ORIGINS = parseAllowedOrigins(Deno.env.get('ALLOWED_ORIGINS'));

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

const SERVICE: Service = { url: env('SUPABASE_URL'), key: env('SUPABASE_SERVICE_ROLE_KEY') };

// 検証済みの JWT から操作者を求める（Auth に問い合わせ、署名・期限・利用者の存在を確かめる）
async function userOf(req: Request): Promise<{ id: string; email: string } | null> {
  const match = /^Bearer (.+)$/.exec(req.headers.get('Authorization') ?? '');
  if (!match) return null;
  const res = await fetch(`${SERVICE.url}/auth/v1/user`, {
    headers: { apikey: SERVICE.key, Authorization: `Bearer ${match[1]}` },
  });
  if (!res.ok) {
    await res.body?.cancel();
    return null;
  }
  const user = await res.json().catch(() => null);
  if (!user || typeof user.id !== 'string' || !UUID.test(user.id) || typeof user.email !== 'string') return null;
  return { id: user.id, email: user.email };
}

// パスワードが合うか。ログインで確かめ、そのログイン（セッション）はすぐに取り消す。
// scope=local で、確かめのために作ったセッションだけを取り消す（画面のログインは残す）
async function passwordMatches(email: string, password: string): Promise<boolean> {
  const res = await fetch(`${SERVICE.url}/auth/v1/token?grant_type=password`, {
    method: 'POST',
    headers: { apikey: SERVICE.key, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password }),
  });
  if (!res.ok) {
    await res.body?.cancel();
    return false;
  }
  const token = (await res.json().catch(() => null))?.access_token;
  if (typeof token === 'string') {
    const out = await fetch(`${SERVICE.url}/auth/v1/logout?scope=local`, {
      method: 'POST',
      headers: { apikey: SERVICE.key, Authorization: `Bearer ${token}` },
    });
    await out.body?.cancel();
    if (!out.ok) console.error('確かめのログインを取り消せなかった', out.status);
  }
  return true;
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

  const user = await userOf(req);
  if (!user) return reply(401, { error: 'auth_required' });

  const length = Number(req.headers.get('Content-Length') ?? '');
  if (!Number.isFinite(length) || length <= 0 || length > MAX_REQUEST_BYTES) {
    return reply(400, { error: 'invalid_request' });
  }
  const body = await req.json().catch(() => null);
  const password = body && typeof body.password === 'string' ? body.password : '';
  if (password === '') return reply(400, { error: 'invalid_request' });
  if (!(await passwordMatches(user.email, password))) return reply(401, { error: 'wrong_password' });

  try {
    await rpc(SERVICE, 'request_withdrawal', { p_user_id: user.id });
  } catch (error) {
    const reason = error instanceof Error ? error.message : '';
    if (reason in DB_ERRORS) return reply(DB_ERRORS[reason], { error: reason });
    console.error('request_withdrawal が失敗', reason);
    return reply(500, { error: 'withdrawal_failed' });
  }

  try {
    await finishWithdrawal(SERVICE, user.id);
  } catch (error) {
    // 段階1は終わっている。運営者が list_stalled_withdrawals で見つけて続ける（DB-25）
    console.error('退会の段階2以降が失敗', error instanceof Error ? error.message : 'unknown');
    return reply(202, { status: 'withdrawing' });
  }
  return reply(200, { status: 'withdrawn' });
}

Deno.serve(async (req) => {
  try {
    return await handle(req);
  } catch (error) {
    console.error('withdraw-account の失敗', error instanceof Error ? error.message : 'unknown');
    return json(500, { error: 'internal_error' });
  }
});
