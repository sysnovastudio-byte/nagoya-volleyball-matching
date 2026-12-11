// 保守の Edge Function（docs/06 の5-8・5-15・7-1・14-5・14-6、DB-25）
//
// 運営者だけが呼ぶ。合言葉（Edge Function の秘密情報 MAINTENANCE_TOKEN）を見出し x-maintenance-token で送る。
// 秘密情報が設定されていなければ、だれも呼べない。画面（ブラウザ）からは呼ばない（Origin があれば断る）。
// 呼び方（運営者、1日1回。docs/13 の PR 9 の記録）：
//   curl -X POST -H "x-maintenance-token: <合言葉>" https://<プロジェクト>.supabase.co/functions/v1/run-maintenance
//
// 処理（順に。途中で失敗したものは次の実行でやり直せる）：
//   1. purge_expired：通知90日・通報の控え1年・非表示の募集の写真の記録1年・退会から1年の同意の記録
//   2. delete_unverified_users：メール未認証で30日を過ぎたアカウント
//   3. list_stalled_withdrawals：止まった退会を、写真のファイルの削除から続ける（_shared/withdrawal.ts）
//   4. 記録のない写真のファイル（置いてから1時間を過ぎたもの）を消す（06の7-1）

import { finishWithdrawal, removeOrphanFiles, rpc, type Service } from '../_shared/withdrawal.ts';

function env(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`環境変数 ${name} がない`);
  return value;
}

const SERVICE: Service = { url: env('SUPABASE_URL'), key: env('SUPABASE_SERVICE_ROLE_KEY') };
const TOKEN = Deno.env.get('MAINTENANCE_TOKEN') ?? '';

function json(status: number, body: Record<string, unknown>): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

// 合言葉を、長さ・中身で時間差が出ないように比べる（ハッシュどうしを全バイト比べる）
async function tokenMatches(given: string): Promise<boolean> {
  if (TOKEN.length < 32) return false; // 未設定・短すぎる合言葉では動かさない
  const digest = async (s: string) =>
    new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)));
  const [a, b] = await Promise.all([digest(given), digest(TOKEN)]);
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a[i] ^ b[i];
  return diff === 0;
}

async function handle(req: Request): Promise<Response> {
  if (req.headers.get('Origin') !== null) return json(403, { error: 'origin_not_allowed' });
  if (req.method !== 'POST') return json(405, { error: 'method_not_allowed' });
  if (!(await tokenMatches(req.headers.get('x-maintenance-token') ?? ''))) {
    return json(401, { error: 'not_allowed' });
  }

  const purged = await rpc(SERVICE, 'purge_expired');
  const unverified = await rpc(SERVICE, 'delete_unverified_users');

  const stalled = (await rpc(SERVICE, 'list_stalled_withdrawals')) as { user_id: string }[];
  let finished = 0;
  const failed: string[] = [];
  for (const { user_id } of stalled) {
    try {
      await finishWithdrawal(SERVICE, user_id);
      finished += 1;
    } catch (error) {
      console.error('退会を続けられなかった', user_id, error instanceof Error ? error.message : 'unknown');
      failed.push(user_id);
    }
  }

  const orphanFiles = await removeOrphanFiles(SERVICE, null);

  return json(200, {
    purged,
    unverified,
    withdrawals: { finished, failed },
    orphan_files: orphanFiles,
  });
}

Deno.serve(async (req) => {
  try {
    return await handle(req);
  } catch (error) {
    console.error('run-maintenance の失敗', error instanceof Error ? error.message : 'unknown');
    return json(500, { error: 'internal_error' });
  }
});
