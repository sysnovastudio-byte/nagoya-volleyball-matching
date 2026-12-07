import { createClient, type SupabaseClient } from '@supabase/supabase-js';

const url = import.meta.env.VITE_SUPABASE_URL;
const key = import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY;

/**
 * Supabase のクライアント。URL と publishable キーがない場合は null（窓口は「接続していない」実装を使う）。
 * 画面に置くのは publishable キーだけ。secret キーは置かない（docs/13 の5-3）。
 * メールのリンクは PKCE（?code=）で受け取り、画面が明示的に確かめる（自動では読まない）。
 */
export const supabase: SupabaseClient | null =
  url && key
    ? createClient(url, key, { auth: { flowType: 'pkce', detectSessionInUrl: false } })
    : null;
