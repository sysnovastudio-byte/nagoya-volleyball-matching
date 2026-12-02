// JPEG のメタデータの切り取り（supabase/functions/upload-event-photo/jpeg.ts）の単体の試験
// 使い方：node --test supabase/tests/functions/（Node 26 は .ts の型を消して読み込む）

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { stripJpegMetadata } from '../../functions/upload-event-photo/jpeg.ts';
import { SECRETS, containsText, makeJpeg, pngBytes } from './jpeg_fixture.mjs';

test('位置情報などのメタデータを切り取り、画像の部分は元のバイトのまま残す', () => {
  const { bytes, clean } = makeJpeg({ width: 1600, height: 1200, withMetadata: true });
  for (const text of Object.values(SECRETS)) assert.ok(containsText(bytes, text), `試験の画像に ${text} がある`);
  const result = stripJpegMetadata(bytes);
  assert.ok(result.ok);
  assert.deepEqual([result.width, result.height], [1600, 1200]);
  assert.deepEqual(Buffer.from(result.bytes), Buffer.from(clean));
  for (const text of Object.values(SECRETS)) assert.ok(!containsText(result.bytes, text), `${text} が残らない`);
  // APP0〜APP15・COM のマーカーが残らない
  for (let i = 0; i + 1 < result.bytes.length; i += 1) {
    if (result.bytes[i] === 0xff) {
      const m = result.bytes[i + 1];
      assert.ok(!(m >= 0xe0 && m <= 0xef) && m !== 0xfe, `マーカー ${m.toString(16)} が残らない`);
    }
  }
});

test('メタデータのない JPEG はそのまま', () => {
  const { bytes } = makeJpeg({ width: 320, height: 240 });
  const result = stripJpegMetadata(bytes);
  assert.ok(result.ok);
  assert.deepEqual(Buffer.from(result.bytes), Buffer.from(bytes));
});

test('JPEG でないものは断る', () => {
  const result = stripJpegMetadata(pngBytes());
  assert.deepEqual(result, { ok: false, reason: 'not_jpeg' });
});

test('途中で切れた JPEG は断る', () => {
  const { bytes } = makeJpeg({ width: 64, height: 64 });
  for (const cut of [3, 10, bytes.length - 1]) {
    assert.equal(stripJpegMetadata(bytes.subarray(0, cut)).ok, false, `${cut} バイトで切ったもの`);
  }
});

test('画像のない JPEG（フレーム・スキャンなし）は断る', () => {
  assert.equal(stripJpegMetadata(Uint8Array.from([0xff, 0xd8, 0xff, 0xd9])).ok, false);
});

test('受け付けない種類（ロスレス・4成分）は断る', () => {
  const { bytes } = makeJpeg({ width: 64, height: 64 });
  const sofAt = Buffer.from(bytes).indexOf(Buffer.from([0xff, 0xc0]));
  const lossless = Uint8Array.from(bytes);
  lossless[sofAt + 1] = 0xc3;
  assert.deepEqual(stripJpegMetadata(lossless), { ok: false, reason: 'unsupported_jpeg' });
  const cmyk = Uint8Array.from(bytes);
  cmyk[sofAt + 9] = 4;
  assert.equal(stripJpegMetadata(cmyk).ok, false);
});
