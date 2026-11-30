import { useRef, useState } from 'react';
import type { EventPhoto } from './types';

/**
 * 募集詳細の写真（2026-11-30 ユーザーの決定）。見出しは「チームの雰囲気」。
 * 1枚ずつ横に送って見る。指で横に動かすほか、「前へ」「次へ」でも送れる（押せる範囲は44px以上）。
 * 写真の説明文は載せる人が入力しないため、何枚目かだけを読み上げる。
 */
export function PhotoSlider({ photos }: { photos: readonly EventPhoto[] }) {
  const trackRef = useRef<HTMLUListElement>(null);
  const [current, setCurrent] = useState(0);
  const last = photos.length - 1;

  const show = (index: number) => {
    const next = Math.min(Math.max(index, 0), last);
    setCurrent(next);
    const track = trackRef.current;
    // 横の位置だけを動かす（ページを縦に動かさない）
    if (track && typeof track.scrollTo === 'function') {
      track.scrollTo({ left: next * track.clientWidth, behavior: 'smooth' });
    }
  };

  return (
    <section aria-labelledby="event-photos-heading">
      <h2 id="event-photos-heading" className="mb-2 text-lg font-bold">
        チームの雰囲気
      </h2>
      <ul
        ref={trackRef}
        aria-label="写真"
        onScroll={(event) => {
          const { scrollLeft, clientWidth } = event.currentTarget;
          if (clientWidth > 0) setCurrent(Math.round(scrollLeft / clientWidth));
        }}
        className="flex snap-x snap-mandatory overflow-x-auto rounded-xl border border-line [scrollbar-width:none]"
      >
        {photos.map((photo, index) => (
          <li
            key={photo.id}
            aria-current={index === current ? 'true' : undefined}
            className="w-full shrink-0 snap-center"
          >
            <img
              src={photo.url}
              alt={`募集の写真（${String(index + 1)}枚目）`}
              width={photo.width}
              height={photo.height}
              loading={index === 0 ? 'eager' : 'lazy'}
              className="aspect-[3/2] w-full object-cover"
            />
          </li>
        ))}
      </ul>
      {photos.length > 1 && (
        <div className="mt-2 flex items-center justify-between gap-3">
          <button
            type="button"
            onClick={() => {
              show(current - 1);
            }}
            disabled={current === 0}
            className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl border border-sub bg-surface px-3 font-bold text-sub disabled:border-line disabled:text-muted"
          >
            <span aria-hidden="true">‹</span>
            <span className="ml-1">前へ</span>
          </button>
          <div className="flex items-center gap-3">
            <ol aria-hidden="true" className="flex gap-1.5">
              {photos.map((photo, index) => (
                <li
                  key={photo.id}
                  className={`size-2 rounded-full ${index === current ? 'bg-main' : 'bg-line'}`}
                />
              ))}
            </ol>
            <p aria-live="polite" className="text-sub">
              {current + 1}／{photos.length}枚
            </p>
          </div>
          <button
            type="button"
            onClick={() => {
              show(current + 1);
            }}
            disabled={current === last}
            className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl border border-sub bg-surface px-3 font-bold text-sub disabled:border-line disabled:text-muted"
          >
            <span className="mr-1">次へ</span>
            <span aria-hidden="true">›</span>
          </button>
        </div>
      )}
    </section>
  );
}
