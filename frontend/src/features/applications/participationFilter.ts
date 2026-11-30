import type { EventState } from '../events/types';
import { isClosedPending } from './ApplicationStatusBadge';
import type { ApplicationStatus, MyParticipation } from './types';

/**
 * SCR-009 の参加する側の絞り込み（2026-11-27 ユーザーの決定）。
 * 「すべて・承認待ち・承認済み・その他」の4つ。「終わったもの」はなくし、「その他」に入れる（2026-11-30 ユーザーの決定）。
 */
export const PARTICIPATION_FILTERS = ['all', 'pending', 'approved', 'other'] as const;

export type ParticipationFilter = (typeof PARTICIPATION_FILTERS)[number];

export const PARTICIPATION_FILTER_LABELS: Record<ParticipationFilter, string> = {
  all: 'すべて',
  pending: '承認待ち',
  approved: '承認済み',
  other: 'その他',
};

/** 終わった募集か。非表示の募集は状態を返さないため、終了日時で決める。 */
export function isPast(
  event: { hidden: true; endsAt: string } | { hidden: false; state: EventState },
  now = new Date(),
) {
  return event.hidden
    ? new Date(event.endsAt) < now
    : event.state === 'ended' || event.state === 'cancelled';
}

/**
 * 応募がどの区分に入るか。終わった募集（終了・中止）は、応募の状態によらず「その他」。
 * 開始後に残った承認待ち（受付終了）と、非表示の募集も「その他」に入れる。
 */
export function participationGroup(
  item: MyParticipation,
  now = new Date(),
): Exclude<ParticipationFilter, 'all'> {
  const { event, status } = item;
  if (isPast(event, now)) return 'other';
  if (event.hidden) return 'other';
  if (status === 'pending') return isClosedPending(status, event.state) ? 'other' : 'pending';
  if (status === 'approved') return 'approved';
  return 'other';
}

/** 「応募一覧」から削除できる状態（2026-11-30 ユーザーの決定）。承認待ち・承認済みは、募集が終わるまで削除できない。 */
const HIDEABLE_STATUSES: readonly ApplicationStatus[] = [
  'rejected',
  'cancelled',
  'retracted',
  'revoked',
];

/**
 * 自分の応募を一覧から削除できるか。終わった募集（終了・中止）と、非表示の募集は状態によらず削除できる
 * （開催前に非表示にした募集は、同時に中止になる。docs/06の14-3）。
 * 表示の切り替えだけ。可否は取得の窓口（本番はDB）が判定する。
 */
export function canHideParticipation(item: MyParticipation, now = new Date()) {
  const { event } = item;
  return event.hidden || isPast(event, now) || HIDEABLE_STATUSES.includes(item.status);
}

export function matchesParticipationFilter(
  item: MyParticipation,
  filter: ParticipationFilter,
  now = new Date(),
) {
  return filter === 'all' || participationGroup(item, now) === filter;
}
