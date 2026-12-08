import { useLayoutEffect, useRef, useState } from 'react';
import type { EventPhoto } from './types';
import { PhotoImage } from './PhotoImage';

/** 指で動かし終えたと見なすまでの時間（ミリ秒） */
const SETTLE_MS = 120;

/**
 * 募集詳細の写真（2026-11-30 ユーザーの決定）。見出しは「チームの雰囲気」。
 * 1枚ずつ横に送って見る。指で横に動かすほか、「前へ」「次へ」でも送れる（押せる範囲は44px以上）。
 * 最後の次は最初に、最初の前は最後に戻る（無限ループ。2026-11-30 ユーザーの決定）。
 * 両端に最後と最初の写しを置き、写しに着いたら本物の位置へ音もなく移す。写しは読み上げない。
 * 写真の説明文は載せる人が入力しないため、何枚目かだけを読み上げる。
 */
export function PhotoSlider({ photos }: { photos: readonly EventPhoto[] }) {
  const trackRef = useRef<HTMLUListElement>(null);
  const settleRef = useRef<number | undefined>(undefined);
  const [current, setCurrent] = useState(0);
  const count = photos.length;
  const loop = count > 1;
  const first = photos[0];
  const last = photos[count - 1];
  // 並びの中の位置。写しがあるときは、1枚目が位置1
  const offset = loop ? 1 : 0;

  const moveTo = (position: number, smooth: boolean) => {
    const track = trackRef.current;
    // 横の位置だけを動かす（ページを縦に動かさない）
    if (track && typeof track.scrollTo === 'function') {
      track.scrollTo({
        left: position * track.clientWidth,
        behavior: smooth ? 'smooth' : 'instant',
      });
    }
  };

  // はじめは1枚目（写しの次）を見せる
  useLayoutEffect(() => {
    if (loop) moveTo(1, false);
  }, [loop]);

  const show = (index: number) => {
    const next = (index + count) % count;
    setCurrent(next);
    // 端をまたぐときは写しへ動かし、着いた後に本物へ移す
    const position = index < 0 ? 0 : index >= count ? count + 1 : next + offset;
    moveTo(position, true);
  };

  const onScroll = (track: HTMLUListElement) => {
    const { scrollLeft, clientWidth } = track;
    if (clientWidth <= 0) return;
    const position = Math.round(scrollLeft / clientWidth);
    setCurrent((((position - offset) % count) + count) % count);
    if (!loop) return;
    window.clearTimeout(settleRef.current);
    settleRef.current = window.setTimeout(() => {
      const settled = Math.round(track.scrollLeft / track.clientWidth);
      if (settled === 0) moveTo(count, false);
      else if (settled === count + 1) moveTo(1, false);
    }, SETTLE_MS);
  };

  const clone = (photo: EventPhoto | undefined, key: string) =>
    photo && (
      <li key={key} aria-hidden="true" className="w-full shrink-0 snap-center">
        <PhotoImage
          src={photo.url}
          alt=""
          width={photo.width}
          height={photo.height}
          loading="lazy"
          className="aspect-[3/2] w-full object-cover"
        />
      </li>
    );

  const buttonClass =
    'inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl border border-sub bg-surface px-3 font-bold text-sub';

  return (
    <section aria-labelledby="event-photos-heading">
      <h2 id="event-photos-heading" className="mb-2 text-lg font-bold">
        チームの雰囲気
      </h2>
      <ul
        ref={trackRef}
        aria-label="写真"
        onScroll={(event) => {
          onScroll(event.currentTarget);
        }}
        className="flex snap-x snap-mandatory overflow-x-auto rounded-xl border border-line [scrollbar-width:none]"
      >
        {loop && clone(last, 'clone-last')}
        {photos.map((photo, index) => (
          <li
            key={photo.id}
            aria-current={index === current ? 'true' : undefined}
            className="w-full shrink-0 snap-center"
          >
            <PhotoImage
              src={photo.url}
              alt={`募集の写真（${String(index + 1)}枚目）`}
              width={photo.width}
              height={photo.height}
              loading={index === 0 ? 'eager' : 'lazy'}
              className="aspect-[3/2] w-full object-cover"
            />
          </li>
        ))}
        {loop && clone(first, 'clone-first')}
      </ul>
      {loop && (
        <div className="mt-2 flex items-center justify-between gap-3">
          <button
            type="button"
            onClick={() => {
              show(current - 1);
            }}
            className={buttonClass}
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
              {current + 1}／{count}枚
            </p>
          </div>
          <button
            type="button"
            onClick={() => {
              show(current + 1);
            }}
            className={buttonClass}
          >
            <span className="mr-1">次へ</span>
            <span aria-hidden="true">›</span>
          </button>
        </div>
      )}
    </section>
  );
}
