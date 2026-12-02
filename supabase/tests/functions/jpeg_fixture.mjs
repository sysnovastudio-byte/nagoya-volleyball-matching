// 試験用の JPEG を作る（画像の道具を使わない）
//
// 白黒の一様な灰色の画像を、ベースラインの JPEG（SOF0）で作る。8×8 の区画ごとに「直流の差 0・終わり（EOB）」だけを書く。
// withMetadata のとき、位置情報（EXIF の GPS）・XMP・IPTC（APP13）・ICC（APP2）・JFIF（APP0）・コメント（COM）と、
// 画像の終わり（EOI）の後ろのデータを加える。clean は、それらを除いた同じ画像（切り取った後に一致するはずのもの）。

export const SECRETS = {
  exif: 'Exif',
  xmp: '35,10.51N-xmp-secret',
  iptc: 'Nagoya-iptc-secret',
  icc: 'icc-secret-profile',
  comment: 'comment-secret',
  trailing: 'TRAILING-SECRET',
};

function u16(n) {
  return [(n >> 8) & 0xff, n & 0xff];
}

function u32(n) {
  return [(n >>> 24) & 0xff, (n >>> 16) & 0xff, (n >>> 8) & 0xff, n & 0xff];
}

function ascii(text) {
  return [...Buffer.from(text, 'latin1')];
}

function segment(marker, body) {
  return [0xff, marker, ...u16(body.length + 2), ...body];
}

// EXIF（ビッグエンディアンの TIFF）。IFD0 に GPS の IFD への位置を置き、緯度・経度を書く（架空の値）
function exifGps() {
  const tiff = [];
  tiff.push(...ascii('MM'), 0x00, 0x2a, ...u32(8));
  // IFD0：1件（0x8825 GPSInfo、LONG、1個、GPS の IFD の位置 26）
  tiff.push(...u16(1), ...u16(0x8825), ...u16(4), ...u32(1), ...u32(26), ...u32(0));
  // GPS の IFD：4件。値の位置は 26 + 2 + 4*12 + 4 = 80
  tiff.push(...u16(4));
  tiff.push(...u16(0x0001), ...u16(2), ...u32(2), 0x4e, 0x00, 0x00, 0x00); // 北緯
  tiff.push(...u16(0x0002), ...u16(5), ...u32(3), ...u32(80)); // 緯度
  tiff.push(...u16(0x0003), ...u16(2), ...u32(2), 0x45, 0x00, 0x00, 0x00); // 東経
  tiff.push(...u16(0x0004), ...u16(5), ...u32(3), ...u32(104)); // 経度
  tiff.push(...u32(0));
  for (const [num, den] of [
    [35, 1],
    [10, 1],
    [3060, 100],
    [136, 1],
    [54, 1],
    [1234, 100],
  ]) {
    tiff.push(...u32(num), ...u32(den));
  }
  return [...ascii('Exif'), 0x00, 0x00, ...tiff];
}

export function makeJpeg({ width, height, withMetadata = false }) {
  const header = [0xff, 0xd8];
  const metadata = withMetadata
    ? [
        ...segment(0xe0, [...ascii('JFIF'), 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00]),
        ...segment(0xe1, exifGps()),
        ...segment(0xe1, [
          ...ascii('http://ns.adobe.com/xap/1.0/'),
          0x00,
          ...ascii(`<x:xmpmeta><exif:GPSLatitude>${SECRETS.xmp}</exif:GPSLatitude></x:xmpmeta>`),
        ]),
        ...segment(0xe2, [...ascii('ICC_PROFILE'), 0x00, 0x01, 0x01, ...ascii(SECRETS.icc)]),
        ...segment(0xed, [
          ...ascii('Photoshop 3.0'),
          0x00,
          ...ascii('8BIM'),
          0x04,
          0x04,
          0x00,
          0x00,
          ...u32(SECRETS.iptc.length + 5),
          0x1c,
          0x02,
          0x5a,
          ...u16(SECRETS.iptc.length),
          ...ascii(SECRETS.iptc),
        ]),
      ]
    : [];
  const dqt = segment(0xdb, [0x00, ...new Array(64).fill(1)]);
  const sof = segment(0xc0, [0x08, ...u16(height), ...u16(width), 0x01, 0x01, 0x11, 0x00]);
  const dhtDc = segment(0xc4, [0x00, 0x01, ...new Array(15).fill(0), 0x00]);
  const dhtAc = segment(0xc4, [0x10, 0x01, ...new Array(15).fill(0), 0x00]);
  const comment = withMetadata ? segment(0xfe, ascii(SECRETS.comment)) : [];
  const sos = segment(0xda, [0x01, 0x01, 0x00, 0x00, 0x3f, 0x00]);
  // 区画ごとに 2 ビット（0・0）。最後のバイトの余りは 1 で埋める
  const blocks = Math.ceil(width / 8) * Math.ceil(height / 8);
  const bits = blocks * 2;
  const data = new Array(Math.ceil(bits / 8)).fill(0);
  const rest = bits % 8;
  if (rest !== 0) data[data.length - 1] = (1 << (8 - rest)) - 1;
  const eoi = [0xff, 0xd9];
  const trailing = withMetadata ? ascii(SECRETS.trailing) : [];

  const full = [...header, ...metadata, ...dqt, ...sof, ...dhtDc, ...dhtAc, ...comment, ...sos, ...data, ...eoi, ...trailing];
  const clean = [...header, ...dqt, ...sof, ...dhtDc, ...dhtAc, ...sos, ...data, ...eoi];
  return { bytes: Uint8Array.from(full), clean: Uint8Array.from(clean) };
}

// PNG の先頭（形式の確認の試験用）
export function pngBytes() {
  return Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ...new Array(56).fill(0)]);
}

export function containsText(bytes, text) {
  return Buffer.from(bytes).includes(Buffer.from(text, 'latin1'));
}
