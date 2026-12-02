// 呼べるサイト（CORS）の判定（docs/06 の7-1）【2026-12-02 ユーザーの決定】
//
// 環境変数 ALLOWED_ORIGINS（Edge Function の秘密情報）に、カンマ区切りで書く。
// - `https://volleiko.com` のようなオリジン：そのサイトだけ（本番）
// - `local`：localhost・127.0.0.1・[::1] と、ローカルネットワークのアドレス（10.x・172.16〜31.x・192.168.x）。
//   ポートと http・https は問わない（開発中）
// 設定がないときは、どのサイトも許さない。
//
// 型を消すだけで動く書き方にしている（Deno と、試験で使う Node の両方で読み込むため）。

function isLocalHost(hostname: string): boolean {
  if (hostname === 'localhost' || hostname === '[::1]') return true;
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(hostname);
  if (!m) return false;
  const [a, b, c, d] = m.slice(1).map(Number);
  if ([a, b, c, d].some((n) => n > 255)) return false;
  return a === 127 || a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

export function parseAllowedOrigins(value: string | undefined): string[] {
  return (value ?? '')
    .split(',')
    .map((item) => item.trim())
    .filter((item) => item.length > 0);
}

export function isAllowedOrigin(origin: string, allowed: string[]): boolean {
  let url: URL;
  try {
    url = new URL(origin);
  } catch {
    return false;
  }
  if (url.protocol !== 'https:' && url.protocol !== 'http:') return false;
  if (url.origin !== origin) return false; // パスなどが付いたものは受け付けない
  for (const item of allowed) {
    if (item === 'local') {
      if (isLocalHost(url.hostname)) return true;
    } else if (item === origin) {
      return true;
    }
  }
  return false;
}
