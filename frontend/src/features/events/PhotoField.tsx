import { useState } from 'react';
import { Button } from '../../components/ui/Button';
import { RequiredMark } from '../../components/ui/FormField';
import { EVENT_LIMITS } from './eventRules';
import {
  PHOTO_REJECTION_MESSAGES,
  PHOTO_TYPES,
  processPhoto,
  type PhotoRejection,
} from './photoProcessing';
import type { EventPhotoUpload } from './types';

interface PhotoFieldProps {
  photos: EventPhotoUpload[];
  consent: boolean;
  error: string | undefined;
  onPhotosChange: (photos: EventPhotoUpload[]) => void;
  onConsentChange: (consent: boolean) => void;
}

/**
 * 募集の写真（2026-11-30 ユーザーの決定）。3枚まで、人物も可。
 * 選んだ写真は画面で縮小し、位置情報など（EXIF）を消してから持つ。
 * 載せるときは「写っている人の同意を得ています」を必須とする。
 */
export function PhotoField({
  photos,
  consent,
  error,
  onPhotosChange,
  onConsentChange,
}: PhotoFieldProps) {
  const [processing, setProcessing] = useState(false);
  const [rejection, setRejection] = useState<PhotoRejection | 'tooMany' | null>(null);
  const remaining = EVENT_LIMITS.photosMax - photos.length;

  const onSelect = async (files: File[]) => {
    if (files.length === 0) return;
    setProcessing(true);
    setRejection(null);
    const added: EventPhotoUpload[] = [];
    let found: PhotoRejection | 'tooMany' | null = files.length > remaining ? 'tooMany' : null;
    for (const file of files.slice(0, remaining)) {
      const result = await processPhoto(file);
      if (result.status === 'ok') added.push(result.photo);
      else found ??= result.reason;
    }
    setProcessing(false);
    setRejection(found);
    if (added.length > 0) onPhotosChange([...photos, ...added]);
  };

  const rejectionMessage =
    rejection === 'tooMany'
      ? `写真は${EVENT_LIMITS.photosMax}枚までです。`
      : rejection
        ? PHOTO_REJECTION_MESSAGES[rejection]
        : null;

  return (
    <fieldset className="flex flex-col gap-2" aria-describedby="event-photos-hint">
      <legend className="mb-1 flex flex-wrap items-center gap-2 font-bold">
        写真
        <RequiredMark />
      </legend>
      <p id="event-photos-hint" className="text-muted">
        {EVENT_LIMITS.photosMax}
        枚まで（JPEG・PNG・WebP）。載せる前に縮小し、撮影した場所などの情報を消します。
      </p>
      {photos.length > 0 && (
        <ul className="flex flex-wrap gap-3">
          {photos.map((photo, index) => (
            <li key={photo.key} className="flex flex-col items-start gap-1">
              <img
                src={photo.previewUrl}
                alt={`写真${String(index + 1)}`}
                width={photo.width}
                height={photo.height}
                className="h-24 w-32 rounded-xl border border-line object-cover"
              />
              <Button
                variant="text"
                size="small"
                aria-label={`写真${String(index + 1)}を取り除く`}
                onClick={() => {
                  URL.revokeObjectURL(photo.previewUrl);
                  URL.revokeObjectURL(photo.thumbnail.previewUrl);
                  onPhotosChange(photos.filter((item) => item.key !== photo.key));
                }}
              >
                取り除く
              </Button>
            </li>
          ))}
        </ul>
      )}
      {remaining > 0 && (
        <label className="flex flex-col gap-1">
          <span className="text-sub">写真を選ぶ（あと{remaining}枚）</span>
          <input
            type="file"
            accept={PHOTO_TYPES.join(',')}
            multiple
            disabled={processing}
            onChange={(event) => {
              const files = Array.from(event.target.files ?? []);
              // 同じ写真を選び直せるように、選んだ内容を空に戻す
              event.target.value = '';
              void onSelect(files);
            }}
            className="min-h-12 w-full min-w-0"
          />
        </label>
      )}
      {processing && (
        <p role="status" className="text-muted">
          写真を縮小しています
        </p>
      )}
      {rejectionMessage && (
        <p role="alert" className="font-bold text-danger">
          {rejectionMessage}
        </p>
      )}
      {photos.length > 0 && (
        <label htmlFor="event-photos" className="flex min-h-11 items-center gap-2 font-bold">
          <input
            id="event-photos"
            type="checkbox"
            checked={consent}
            aria-invalid={error ? true : undefined}
            aria-describedby={error ? 'event-photos-error' : undefined}
            aria-required
            onChange={(event) => {
              onConsentChange(event.target.checked);
            }}
            className="size-5 accent-main"
          />
          写っている人の同意を得ています
          <RequiredMark required />
        </label>
      )}
      {error && (
        <p id="event-photos-error" className="font-bold text-danger">
          {error}
        </p>
      )}
    </fieldset>
  );
}

/** 公開前の確認に示す、写真の小さな一覧。 */
export function PhotoThumbnails({ photos }: { photos: { key: string; previewUrl: string }[] }) {
  return (
    <ul className="mt-1 flex flex-wrap gap-2">
      {photos.map((photo, index) => (
        <li key={photo.key}>
          <img
            src={photo.previewUrl}
            alt={`写真${String(index + 1)}`}
            className="h-20 w-28 rounded-lg border border-line object-cover"
          />
        </li>
      ))}
    </ul>
  );
}
