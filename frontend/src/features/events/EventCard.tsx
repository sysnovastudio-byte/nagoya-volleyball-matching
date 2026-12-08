import type { ReactNode } from 'react';
import { Link } from 'react-router';
import { EventStateBadge } from './EventStateBadge';
import { PhotoImage } from './PhotoImage';
import {
  areaLabel,
  formatFee,
  formatTimeRange,
  kindLabel,
  levelsLabel,
  toDateParts,
} from './format';
import type { EventState, PublicEvent } from './types';

/**
 * 受付中と満員を、札のほかに日付の面と募集人数の面の色でも分ける（docs/11の5-2「状態の色」）。
 * 受付中はメイン、満員はアクセントの色み。そのほかの状態は灰色にする。
 */
const AVAILABILITY_LOOKS: Partial<Record<EventState, { date: string }>> = {
  open: { date: 'bg-main-tint text-main-strong' },
  full: { date: 'bg-accent-tint text-accent-ink' },
};

const OTHER_LOOK = { date: 'bg-canvas text-sub' };

interface EventCardProps {
  event: PublicEvent;
}

/** 募集一覧の一件（docs/10の11-3）。開催場所住所は扱わない。 */
export function EventCard({ event }: EventCardProps) {
  const start = toDateParts(event.startsAt);
  const look = AVAILABILITY_LOOKS[event.state] ?? OTHER_LOOK;

  return (
    <article className="relative flex h-full gap-3.5 rounded-2xl border border-line bg-surface p-4 shadow-xs hover:border-main">
      {/* 左の列：日付と、その下に1枚目の写真の小さい版 */}
      <div className="flex w-16 shrink-0 flex-col gap-2 self-start">
        <p
          className={`flex flex-col items-center rounded-xl py-2.5 leading-tight font-bold ${look.date}`}
        >
          <span className="text-xl">
            {start.month}/{start.day}
          </span>
          <span>
            <span className="sr-only">（</span>
            {start.weekday}
            <span className="sr-only">曜日）</span>
          </span>
        </p>
        {/* 1枚目の写真の小さい版（2026-11-30 ユーザーの決定）。日付の下に置く。内容は文字で示すため、読み上げでは飛ばす */}
        {event.thumbnailUrl && (
          <PhotoImage
            src={event.thumbnailUrl}
            alt=""
            width={64}
            height={64}
            loading="lazy"
            className="size-16 rounded-xl border border-line object-cover"
          />
        )}
      </div>
      <div className="flex min-w-0 grow flex-col items-start gap-1">
        <EventStateBadge state={event.state} />
        <h3 className="text-lg leading-normal font-bold">
          {/* カード全体を押せるようにする */}
          <Link
            to={`/events/${event.id}`}
            className="after:absolute after:inset-0 after:rounded-2xl"
          >
            {event.title}
          </Link>
        </h3>
        {/* 項目ごとに名前を付け、1行ずつ示す（2026-11-30 ユーザーの決定） */}
        <dl className="flex w-full flex-col gap-0.5">
          <CardItem label="開催時間">{formatTimeRange(event.startsAt, event.endsAt)}</CardItem>
          <CardItem label="開催場所">{areaLabel(event.area)}</CardItem>
          {event.kind && <CardItem label="種別">{kindLabel(event.kind)}</CardItem>}
          <CardItem label="対象レベル">{levelsLabel(event.targetLevels)}</CardItem>
          <CardItem label="参加費">{formatFee(event.fee)}</CardItem>
          {/* 募集人数だけ少し目立たせる（色の面と太い文字。2026-11-30 ユーザーの決定） */}
          <CardItem label="募集人数">
            <span
              className={`rounded-lg px-2 py-0.5 text-lg font-bold whitespace-nowrap ${look.date}`}
            >
              {event.state === 'full'
                ? `満員（募集${event.capacity}人）`
                : `残り${event.remaining}／${event.capacity}人`}
            </span>
          </CardItem>
        </dl>
      </div>
    </article>
  );
}

/** カードの1項目。名前（「開催時間：」など）と内容を1行に示す。主催者は示さない（2026-11-30 ユーザーの決定）。 */
function CardItem({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex flex-wrap items-center gap-x-1">
      <dt className="shrink-0 text-muted">{label}：</dt>
      <dd className="min-w-0 break-words">{children}</dd>
    </div>
  );
}
