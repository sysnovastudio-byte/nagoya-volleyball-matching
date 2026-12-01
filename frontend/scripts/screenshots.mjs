/* global window, document, PopStateEvent -- page.evaluate の中はブラウザで動く */
// 【開発用】各画面を決まった幅で撮り、横スクロールの有無を調べる（docs/11の5-1）。
// 使い方：npm run screenshots（frontend で）。画像は ../review/screenshots に置く（review/ は Git に入れない）。
// 開発用のダミーデータ（開発用の帯）で利用者を切り替えて撮る。本番のデータには触れない。
import { mkdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright';
import { createServer } from 'vite';

const WIDTHS = [360, 768, 1024, 1280, 1440, 1920];
const OUT_DIR = fileURLToPath(new URL('../../review/screenshots/', import.meta.url));

/** 利用者（開発用の帯の値。guest は未ログイン）ごとの画面。 */
const SCREENS = {
  guest: [
    ['home', '/'],
    ['event-detail', '/events/dev-beginner-afternoon'],
    ['login', '/login'],
    ['signup', '/signup'],
    ['signup-sent', '/signup/sent'],
    ['resend', '/auth/resend'],
    ['password-reset', '/password-reset'],
    ['terms', '/terms'],
    ['privacy', '/privacy'],
    ['not-found', '/no-such-page'],
  ],
  'dev-user-a': [
    ['home', '/'],
    ['event-detail', '/events/dev-family-morning'],
    ['activity', '/activity'],
    ['conversations', '/conversations'],
    ['conversation', '/conversations/dev-conv-approved'],
    ['notifications', '/notifications'],
    ['profile', '/profile'],
    ['profile-edit', '/profile/edit'],
    ['user-profile', '/users/dev-user-b'],
    ['settings', '/settings'],
    ['withdraw', '/settings/withdraw'],
    ['report', '/report/event/dev-beginner-afternoon'],
  ],
  'dev-user-b': [
    ['home', '/'],
    ['event-detail-host', '/events/dev-beginner-afternoon'],
    ['create-event', '/events/new'],
    ['applicants', '/events/dev-beginner-afternoon/applicants'],
    ['activity', '/activity'],
  ],
  'dev-user-suspended': [['home', '/']],
  'dev-admin': [
    ['admin', '/admin'],
    ['admin-reports', '/admin/reports'],
    ['admin-report', '/admin/reports/dev-report-1'],
    ['admin-users', '/admin/users'],
    ['admin-user', '/admin/users/dev-user-a'],
  ],
};

const only = process.argv[2];
const server = await createServer({ server: { port: 5199, strictPort: true }, logLevel: 'error' });
await server.listen();
const browser = await chromium.launch();
const problems = [];
await mkdir(OUT_DIR, { recursive: true });

try {
  for (const width of WIDTHS) {
    const page = await browser.newPage({ viewport: { width, height: 900 } });
    for (const [persona, screens] of Object.entries(SCREENS)) {
      // ログインは保存されないため、最初の画面で帯から選び、以降はアプリの中で移動する
      await page.goto('http://localhost:5199/');
      await page.getByLabel('表示する利用者').selectOption(persona);
      for (const [name, path] of screens) {
        const file = `${persona}--${name}--${width}.png`;
        if (only && !file.includes(only)) continue;
        await page.evaluate((to) => {
          window.history.pushState({}, '', to);
          window.dispatchEvent(new PopStateEvent('popstate'));
        }, path);
        await page.waitForLoadState('networkidle');
        await page.waitForTimeout(400);
        const overflow = await page.evaluate(
          () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
        );
        if (overflow > 0) problems.push(`${file}: 横に ${overflow}px はみ出す`);
        await page.screenshot({ path: `${OUT_DIR}${file}`, fullPage: true });
      }
    }
    await page.close();
  }
} finally {
  await browser.close();
  await server.close();
}

console.log(problems.length ? problems.join('\n') : '横スクロール：なし');
console.log(`画像：${OUT_DIR}`);
