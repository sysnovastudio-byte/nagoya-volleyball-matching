// 退会の段階2〜5（docs/06 の5-8・14-5）。withdraw-account と run-maintenance（止まった退会の再開）で使う。
// 段階1（request_withdrawal・start_withdrawal_by_operator）の後に呼ぶ。どの段階も再実行してよい。
//   2. 主催した募集の写真のファイルを消す（記録は段階1で消えている。list_orphan_photo_files で求める）
//   4・5. finalize_withdrawal：ファイルが残っていないことを DB が確かめ、認証アカウントを消して withdrawn にする

export const PHOTO_BUCKET = 'event-photos';

export interface Service {
  url: string;
  key: string;
}

function headers(service: Service, extra: Record<string, string> = {}): Record<string, string> {
  return { apikey: service.key, Authorization: `Bearer ${service.key}`, ...extra };
}

// サーバー専用の関数を呼ぶ。失敗したら DB の理由（例外の文言）を投げる
export async function rpc(service: Service, name: string, args: Record<string, unknown> = {}): Promise<unknown> {
  const res = await fetch(`${service.url}/rest/v1/rpc/${name}`, {
    method: 'POST',
    headers: headers(service, { 'Content-Type': 'application/json' }),
    body: JSON.stringify(args),
  });
  const body = await res.json().catch(() => null);
  if (!res.ok) {
    throw new Error(body && typeof body.message === 'string' ? body.message : `${name}_failed`);
  }
  return body;
}

// Storage のファイルを消す（SQL からは消せない）。すでにないものは成功とみなされる
export async function removeFiles(service: Service, paths: string[]): Promise<void> {
  if (paths.length === 0) return;
  const res = await fetch(`${service.url}/storage/v1/object/${PHOTO_BUCKET}`, {
    method: 'DELETE',
    headers: headers(service, { 'Content-Type': 'application/json' }),
    body: JSON.stringify({ prefixes: paths }),
  });
  await res.body?.cancel();
  if (!res.ok) throw new Error('storage_remove_failed');
}

// 記録のない写真のファイルを、なくなるまで消す（1回1000件。p_user_id がなければ置いてから1時間を過ぎたものだけ）
export async function removeOrphanFiles(service: Service, userId: string | null): Promise<number> {
  let removed = 0;
  for (let i = 0; i < 100; i += 1) {
    const paths = (await rpc(service, 'list_orphan_photo_files', { p_user_id: userId })) as string[];
    if (!Array.isArray(paths) || paths.length === 0) return removed;
    await removeFiles(service, paths);
    removed += paths.length;
  }
  throw new Error('too_many_files');
}

export async function finishWithdrawal(service: Service, userId: string): Promise<void> {
  await removeOrphanFiles(service, userId);
  await rpc(service, 'finalize_withdrawal', { p_user_id: userId });
}
