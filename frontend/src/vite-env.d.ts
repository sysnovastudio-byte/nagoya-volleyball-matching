/// <reference types="vite/client" />

interface ImportMetaEnv {
  readonly VITE_SUPABASE_URL?: string;
  readonly VITE_SUPABASE_PUBLISHABLE_KEY?: string;
  /** 'true' のときだけ、開発時にダミーの窓口（src/dev/）を使う */
  readonly VITE_USE_DEV_DATA?: string;
  /** Cloudflare Turnstile のサイトキー（公開してよい値）。ない場合は Bot対策の確認を求めない */
  readonly VITE_TURNSTILE_SITE_KEY?: string;
}
