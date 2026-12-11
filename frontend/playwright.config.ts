import { defineConfig, devices } from '@playwright/test';

const PORT = 5198;

/**
 * 主要な流れの E2E（docs/08 の5章）。開発用のダミーデータ（VITE_USE_DEV_DATA=true）で開発サーバーを動かし、
 * ブラウザで操作する。Supabase にはつながない（.env.local の値より、この環境変数が優先される）。
 */
export default defineConfig({
  testDir: './e2e',
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 1 : 0,
  reporter: process.env.CI ? [['list'], ['html', { open: 'never' }]] : 'list',
  use: {
    baseURL: `http://localhost:${PORT}`,
    locale: 'ja-JP',
    timezoneId: 'Asia/Tokyo',
    trace: 'retain-on-failure',
  },
  projects: [
    { name: 'pc', use: { ...devices['Desktop Chrome'] } },
    { name: 'mobile', use: { ...devices['Pixel 7'] } },
  ],
  webServer: {
    command: `npx vite --port ${PORT} --strictPort`,
    url: `http://localhost:${PORT}`,
    reuseExistingServer: !process.env.CI,
    env: { VITE_USE_DEV_DATA: 'true', VITE_TURNSTILE_SITE_KEY: '' },
  },
});
