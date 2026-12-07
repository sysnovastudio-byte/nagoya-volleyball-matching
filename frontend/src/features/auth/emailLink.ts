/**
 * メールのリンクから、確かめる値を取り出す。Supabase Auth は `?code=`（PKCE）、ダミーは `?token=` で渡す。
 * Supabase Auth は、期限切れ・使用済みのリンクを `error_code=otp_expired` を付けて戻す（クエリか # の後ろ）。
 */
export function readEmailLink(
  search: URLSearchParams,
  hash: string,
): { value: string; expired: boolean } {
  const errorCode =
    search.get('error_code') ?? new URLSearchParams(hash.replace(/^#/, '')).get('error_code');
  return {
    value: search.get('code') ?? search.get('token') ?? '',
    expired: errorCode === 'otp_expired',
  };
}
