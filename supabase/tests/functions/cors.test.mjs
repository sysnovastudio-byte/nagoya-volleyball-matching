// 呼べるサイト（supabase/functions/upload-event-photo/cors.ts）の単体の試験
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { isAllowedOrigin, parseAllowedOrigins } from '../../functions/upload-event-photo/cors.ts';

test('local：localhost とローカルネットワークのアドレスだけ', () => {
  const allowed = parseAllowedOrigins('local');
  for (const o of ['http://localhost:5173', 'http://127.0.0.1:4173', 'http://[::1]:5173', 'http://192.168.1.20:5173',
    'http://10.0.0.5:5173', 'http://172.16.0.1:5173', 'http://172.31.255.255', 'https://localhost']) {
    assert.ok(isAllowedOrigin(o, allowed), o);
  }
  for (const o of ['https://volleiko.com', 'http://172.32.0.1:5173', 'http://192.169.0.1', 'http://8.8.8.8',
    'http://localhost.evil.example', 'http://192.168.1.300', 'null', 'file://', 'http://localhost:5173/path']) {
    assert.ok(!isAllowedOrigin(o, allowed), o);
  }
});

test('本番：volleiko.com だけ', () => {
  const allowed = parseAllowedOrigins('https://volleiko.com');
  assert.ok(isAllowedOrigin('https://volleiko.com', allowed));
  for (const o of ['http://volleiko.com', 'https://www.volleiko.com', 'https://volleiko.com.evil.example', 'http://localhost:5173']) {
    assert.ok(!isAllowedOrigin(o, allowed), o);
  }
});

test('設定がないときは、どのサイトも許さない', () => {
  assert.deepEqual(parseAllowedOrigins(undefined), []);
  assert.ok(!isAllowedOrigin('http://localhost:5173', parseAllowedOrigins('')));
});
