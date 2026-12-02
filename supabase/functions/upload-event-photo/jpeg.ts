// JPEG の確認と、メタデータの切り取り（docs/06 の7-1）
//
// 画像を描き直さない（デコード・再圧縮をしない）。JPEG のマーカーの並びを読み、画像の表示に要る部分
// （量子化表・ハフマン表・フレーム・スキャン・リスタートの間隔）だけを、元のバイトのまま残す。
// 切り取るもの：APP0〜APP15（EXIF・位置情報・XMP・ICC・IPTC（APP13）・JFIF の縮小画像など）、COM（コメント）、
// 画像の終わり（EOI）より後ろのデータ（複数画像の2枚目など）。
// 受け付ける形式：ベースライン・拡張・プログレッシブの DCT（SOF0・SOF1・SOF2）、成分は1（白黒）か3、8ビット。
// それ以外（ロスレス・算術符号・階層・CMYK など）は断る。画面（canvas）が作る JPEG はこの範囲に入る。
//
// 型を消すだけで動く書き方にしている（Deno と、試験で使う Node の両方で読み込むため）。

export type JpegResult =
  | { ok: true; bytes: Uint8Array; width: number; height: number }
  | { ok: false; reason: string };

const SOI = 0xd8;
const EOI = 0xd9;
const SOS = 0xda;
const DQT = 0xdb;
const DHT = 0xc4;
const DRI = 0xdd;
const COM = 0xfe;

function isApp(marker: number): boolean {
  return marker >= 0xe0 && marker <= 0xef;
}

function isRst(marker: number): boolean {
  return marker >= 0xd0 && marker <= 0xd7;
}

// 受け付けるフレームの種類（SOF0：ベースライン、SOF1：拡張、SOF2：プログレッシブ。いずれもハフマン符号）
function isAcceptedSof(marker: number): boolean {
  return marker === 0xc0 || marker === 0xc1 || marker === 0xc2;
}

function fail(reason: string): JpegResult {
  return { ok: false, reason };
}

export function stripJpegMetadata(input: Uint8Array): JpegResult {
  const len = input.length;
  if (len < 4 || input[0] !== 0xff || input[1] !== SOI) {
    return fail('not_jpeg');
  }

  const parts: Uint8Array[] = [input.subarray(0, 2)];
  let pos = 2;
  let width = 0;
  let height = 0;
  let sawFrame = false;
  let sawScan = false;

  while (true) {
    if (pos >= len) return fail('truncated');
    if (input[pos] !== 0xff) return fail('broken_marker');
    // マーカーの前の詰め物（0xFF の連続）を飛ばす
    while (pos < len && input[pos] === 0xff) pos += 1;
    if (pos >= len) return fail('truncated');
    const marker = input[pos];
    pos += 1;

    if (marker === EOI) {
      if (!sawFrame || !sawScan) return fail('no_image');
      parts.push(new Uint8Array([0xff, EOI]));
      break;
    }
    if (marker === SOI || marker === 0x00 || marker === 0x01 || isRst(marker)) {
      return fail('unexpected_marker');
    }

    if (pos + 2 > len) return fail('truncated');
    const segLen = (input[pos] << 8) | input[pos + 1];
    if (segLen < 2 || pos + segLen > len) return fail('truncated');
    const segStart = pos - 2; // 0xFF とマーカーを含める
    const segEnd = pos + segLen;
    const body = input.subarray(pos + 2, segEnd);

    if (isApp(marker) || marker === COM) {
      // メタデータ：切り取る
      pos = segEnd;
      continue;
    }

    if (isAcceptedSof(marker)) {
      if (sawFrame) return fail('multiple_frames');
      if (body.length < 6) return fail('broken_frame');
      const precision = body[0];
      height = (body[1] << 8) | body[2];
      width = (body[3] << 8) | body[4];
      const components = body[5];
      if (precision !== 8) return fail('unsupported_jpeg');
      if (width === 0 || height === 0) return fail('unsupported_jpeg'); // 高さを後で示す形（DNL）は受け付けない
      if (components !== 1 && components !== 3) return fail('unsupported_jpeg');
      if (body.length !== 6 + components * 3) return fail('broken_frame');
      sawFrame = true;
      parts.push(input.subarray(segStart, segEnd));
      pos = segEnd;
      continue;
    }

    if (marker === DQT || marker === DHT || marker === DRI) {
      parts.push(input.subarray(segStart, segEnd));
      pos = segEnd;
      continue;
    }

    if (marker === SOS) {
      if (!sawFrame) return fail('scan_before_frame');
      sawScan = true;
      // スキャンの見出しの後ろに、圧縮した画像のデータが続く。次のマーカー（0xFF の後ろが 0x00 でも
      // リスタート（RST0〜7）でも詰め物（0xFF）でもないもの）の手前までを、そのまま残す
      let p = segEnd;
      while (true) {
        if (p + 1 >= len) return fail('truncated');
        if (input[p] === 0xff) {
          const next = input[p + 1];
          if (next === 0x00 || isRst(next)) {
            p += 2;
            continue;
          }
          if (next === 0xff) {
            p += 1;
            continue;
          }
          break;
        }
        p += 1;
      }
      parts.push(input.subarray(segStart, p));
      pos = p;
      continue;
    }

    // ほかのフレームの種類（ロスレス・算術符号・階層など）、DNL、拡張のマーカーなどは受け付けない
    return fail('unsupported_jpeg');
  }

  let total = 0;
  for (const part of parts) total += part.length;
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const part of parts) {
    bytes.set(part, offset);
    offset += part.length;
  }
  return { ok: true, bytes, width, height };
}
