import type { EventPhotoUpload } from './types';

/**
 * 募集の写真を、載せる前に画面で縮小し、位置情報など（EXIF）を消す（2026-11-30 ユーザーの決定）。
 * 画像を描き直して新しいファイルを作るため、元のファイルの付加情報は残らない。
 * 本番では、Storage のバケットの設定でも形式と容量を制限する（docs/06の7章）。
 * 画面の処理は送る人が変えられるため、DB・Storage 側の制限が正となる。
 */

/** 受け付ける形式。 */
export const PHOTO_TYPES = ['image/jpeg', 'image/png', 'image/webp'] as const;

/** 選べる元のファイルの大きさ。縮小の前の上限 */
export const PHOTO_INPUT_MAX_BYTES = 20 * 1024 * 1024;

/** 縮小後の長い辺 */
export const PHOTO_MAX_EDGE = 1600;

/** 保存する写真の大きさ（docs/06の7章の2MB） */
export const PHOTO_OUTPUT_MAX_BYTES = 2 * 1024 * 1024;

export type PhotoRejection = 'type' | 'tooLarge' | 'unreadable';

export type PhotoResult =
  { status: 'ok'; photo: EventPhotoUpload } | { status: 'rejected'; reason: PhotoRejection };

export const PHOTO_REJECTION_MESSAGES: Record<PhotoRejection, string> = {
  type: 'JPEG・PNG・WebP の写真を選んでください。',
  tooLarge: '20MB以下の写真を選んでください。',
  unreadable: '写真を読み込めませんでした。別の写真を選んでください。',
};

function isPhotoType(type: string): type is (typeof PHOTO_TYPES)[number] {
  return (PHOTO_TYPES as readonly string[]).includes(type);
}

function toBlob(canvas: HTMLCanvasElement, quality: number) {
  return new Promise<Blob | null>((resolve) => {
    canvas.toBlob(resolve, 'image/jpeg', quality);
  });
}

/** 一覧のカード用の小さい版の長い辺（2026-11-30 ユーザーの決定：小さい版も保存する） */
export const THUMBNAIL_MAX_EDGE = 320;

let keySeed = 0;

/** 長い辺を maxEdge に縮めて、JPEG に描き直す。透明な部分は白にする。 */
async function drawJpeg(bitmap: ImageBitmap, maxEdge: number) {
  const scale = Math.min(1, maxEdge / Math.max(bitmap.width, bitmap.height));
  const width = Math.max(1, Math.round(bitmap.width * scale));
  const height = Math.max(1, Math.round(bitmap.height * scale));
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  const context = canvas.getContext('2d');
  if (!context) return null;
  context.fillStyle = '#ffffff';
  context.fillRect(0, 0, width, height);
  context.drawImage(bitmap, 0, 0, width, height);
  // 2MBを超える場合は、画質を下げて描き直す
  for (const quality of [0.85, 0.7, 0.55]) {
    const blob = await toBlob(canvas, quality);
    if (blob && blob.size <= PHOTO_OUTPUT_MAX_BYTES) {
      return { blob, width, height, previewUrl: URL.createObjectURL(blob) };
    }
  }
  return null;
}

/**
 * 写真を縮小し、JPEG に描き直す（保存は JPEG だけ、2026-11-30 ユーザーの決定）。
 * 描き直すと、撮影した位置・端末などの付加情報は残らない。向きは付加情報のとおりに直してから描く。
 * 本番では、サーバー側（Edge Functions）でも描き直して付加情報を消す（docs/13 の PR 3）。
 */
export async function processPhoto(file: File): Promise<PhotoResult> {
  if (!isPhotoType(file.type)) return { status: 'rejected', reason: 'type' };
  if (file.size > PHOTO_INPUT_MAX_BYTES) return { status: 'rejected', reason: 'tooLarge' };
  let bitmap: ImageBitmap;
  try {
    bitmap = await createImageBitmap(file, { imageOrientation: 'from-image' });
  } catch {
    return { status: 'rejected', reason: 'unreadable' };
  }
  try {
    const photo = await drawJpeg(bitmap, PHOTO_MAX_EDGE);
    const thumbnail = photo && (await drawJpeg(bitmap, THUMBNAIL_MAX_EDGE));
    if (!photo || !thumbnail) return { status: 'rejected', reason: 'tooLarge' };
    keySeed += 1;
    return {
      status: 'ok',
      photo: { ...photo, key: `photo-${String(keySeed)}`, contentType: 'image/jpeg', thumbnail },
    };
  } finally {
    bitmap.close();
  }
}
