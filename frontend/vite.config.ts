import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import { defineConfig } from 'vitest/config';
import { SERVICE_NAME } from './src/lib/serviceName.ts';

export default defineConfig({
  plugins: [
    react(),
    tailwindcss(),
    // index.html の題名も、画面と同じ定数から入れる
    {
      name: 'service-name',
      transformIndexHtml: (html) => html.replaceAll('%SERVICE_NAME%', SERVICE_NAME),
    },
  ],
  test: {
    environment: 'jsdom',
    setupFiles: ['./src/test/setup.ts'],
    restoreMocks: true,
    // 画面の試験は、.env.local の有無にかかわらずダミーで動かす（docs/13 の4-2）
    env: { VITE_USE_DEV_DATA: 'true', VITE_TURNSTILE_SITE_KEY: '' },
  },
});
