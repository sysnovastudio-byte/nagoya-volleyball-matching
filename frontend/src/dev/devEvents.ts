import type { ApplicationStatus, RevokeReason } from '../features/applications/types';
import type { EventLocation, EventPhoto, PublicEvent } from '../features/events/types';
import { DEV_MEMBER_IDS } from './devUsers';
import { markDevModule } from './marker';
import courtDayThumb from './photos/court-day-thumb.jpg';
import courtDay from './photos/court-day.jpg';
import courtEveningThumb from './photos/court-evening-thumb.jpg';
import courtEvening from './photos/court-evening.jpg';
import courtGymThumb from './photos/court-gym-thumb.jpg';
import courtGym from './photos/court-gym.jpg';
import courtNightThumb from './photos/court-night-thumb.jpg';
import courtNight from './photos/court-night.jpg';

markDevModule('DEV-ONLY-DUMMY-DATA:devEvents');

/**
 * 【開発専用】保存されている募集の形。画面に返す前に、状態・残り枠・主催者の名前を決める。
 * 承認済みの人数は保存せず、応募から数える（docs/06の5-1）。
 */
export interface DevEventRecord extends Omit<
  PublicEvent,
  'remaining' | 'state' | 'hostNickname' | 'thumbnailUrl'
> {
  hostId: string;
  /** MVPには締切がない（docs/06の14-1・M-03、SD-05）ため、受付中か中止だけ */
  status: 'open' | 'cancelled';
  hidden: boolean;
  /** 作成した画面から送られた二重送信の防止の値。最初からある募集は null */
  clientRequestId: string | null;
  /** サークルのホームページ。ない場合は省く */
  websiteUrl?: string | null;
  /** 写真。画面で作成したときだけ、画面の中のURLで持つ（ブラウザに保存しない） */
  photos?: EventPhoto[];
  /** 主催者が「募集一覧」から削除した日時（2026-11-30 ユーザーの決定）。主催者の一覧から隠すだけ */
  hiddenByHostAt?: Date | null;
}

/**
 * 【開発専用】架空の写真（コートとボールのイラスト。人物・実在の場所を含めない）。
 * src/dev/ に置くため、本番用のビルドには含まれない。本体は1200×800、小さい版は320×213。
 */
const DEV_PHOTO_SOURCES = {
  day: [courtDay, courtDayThumb],
  evening: [courtEvening, courtEveningThumb],
  night: [courtNight, courtNightThumb],
  gym: [courtGym, courtGymThumb],
} as const;

function devPhotos(eventId: string, ...names: (keyof typeof DEV_PHOTO_SOURCES)[]): EventPhoto[] {
  return names.map((name, index) => ({
    id: `${eventId}-photo-${String(index + 1)}`,
    url: DEV_PHOTO_SOURCES[name][0],
    width: 1200,
    height: 800,
    thumbnailUrl: DEV_PHOTO_SOURCES[name][1],
  }));
}

/** ページ分け（1ページ10件）を確かめるための、架空の募集の数。 */
export const DEV_FILLER_EVENT_COUNT = 12;

const HOUR_MS = 60 * 60 * 1000;
const DAY_MS = 24 * HOUR_MS;
const JST_OFFSET_MS = 9 * HOUR_MS;

/** 今日から数えた日の、日本時間の時刻を返す。 */
function jst(now: Date, daysFromNow: number, hour: number, minute = 0) {
  const today = new Date(now.getTime() + JST_OFFSET_MS);
  const utc = Date.UTC(
    today.getUTCFullYear(),
    today.getUTCMonth(),
    today.getUTCDate() + daysFromNow,
    hour,
    minute,
  );
  return new Date(utc - JST_OFFSET_MS).toISOString();
}

/** 架空の募集。実在の住所・連絡先・人や団体を含めない。 */
export function createDevEvents(now: Date): DevEventRecord[] {
  return [
    {
      id: 'dev-beginner-afternoon',
      photos: devPhotos('dev-beginner-afternoon', 'gym', 'day', 'evening'),
      title: 'はじめて歓迎！土曜の午後バレー',
      startsAt: jst(now, 10, 13),
      endsAt: jst(now, 10, 16),
      area: { municipality: 'nagoya', ward: 'nakamura' },
      targetLevels: ['inexperienced', 'beginner'],
      kind: 'mixed',
      description:
        'はじめての方も、久しぶりの方も歓迎です。前半は基礎練習、後半はゆるい試合をします。途中の休憩も多めにとります。',
      belongings: '室内シューズ、飲み物、タオル',
      capacity: 12,
      fee: 500,
      hostId: 'dev-user-b',
      status: 'open',
      hidden: false,
      clientRequestId: null,
      // 例示用の予約されたドメイン（実在のサークルではない）
      websiteUrl: 'https://www.example.com/volleyball-circle',
    },
    {
      id: 'dev-easy-morning',
      title: '日曜朝のゆるバレー',
      startsAt: jst(now, 11, 9),
      endsAt: jst(now, 11, 11, 30),
      area: { municipality: 'nagoya', ward: 'midori' },
      targetLevels: ['beginner', 'experienced'],
      kind: null,
      description: '体を動かしたい人の朝の会です。',
      belongings: null,
      capacity: 10,
      fee: 300,
      hostId: 'dev-host-haru',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-weekday-night',
      photos: devPhotos('dev-weekday-night', 'night', 'gym'),
      title: '平日夜にしっかり動く会',
      startsAt: jst(now, 14, 18, 30),
      endsAt: jst(now, 14, 21),
      area: { municipality: 'ichinomiya', ward: null },
      targetLevels: ['experienced'],
      kind: 'men',
      description: null,
      belongings: '室内シューズ、サポーター',
      capacity: 14,
      fee: 700,
      hostId: 'dev-host-minato',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-spike-practice',
      title: 'スパイク練習会',
      startsAt: jst(now, 17, 17),
      endsAt: jst(now, 17, 20),
      area: { municipality: 'toyota', ward: null },
      targetLevels: ['experienced'],
      kind: 'women',
      description: 'スパイクを中心に練習します。',
      belongings: '室内シューズ',
      capacity: 8,
      fee: 600,
      hostId: 'dev-host-tsubasa',
      // MVPには締切がない（M-03）ため、受付中にする
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-family-morning',
      photos: devPhotos('dev-family-morning', 'day'),
      title: '家族や友人と楽しむ午前バレー',
      startsAt: jst(now, 18, 10),
      endsAt: jst(now, 18, 12),
      area: { municipality: 'nagoya', ward: 'nakamura' },
      targetLevels: ['inexperienced', 'beginner', 'experienced'],
      kind: 'mixed',
      description: '各自で1人ずつ応募してください。',
      belongings: '動きやすい服装',
      capacity: 16,
      fee: 0,
      hostId: 'dev-host-yui',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    // ここから下は、未ログインの一覧に出ないことを確かめるためのもの
    {
      id: 'dev-ongoing',
      title: '開催中の会（一覧に出ない）',
      startsAt: new Date(now.getTime() - HOUR_MS).toISOString(),
      endsAt: new Date(now.getTime() + HOUR_MS).toISOString(),
      area: { municipality: 'nagoya', ward: 'naka' },
      targetLevels: ['beginner'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 10,
      fee: 400,
      hostId: 'dev-user-b',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-ended',
      title: '終了した会（見られない）',
      startsAt: new Date(now.getTime() - 4 * HOUR_MS).toISOString(),
      endsAt: new Date(now.getTime() - 2 * HOUR_MS).toISOString(),
      area: { municipality: 'nagoya', ward: 'naka' },
      targetLevels: ['beginner'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 10,
      fee: 400,
      hostId: 'dev-host-haru',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-cancelled',
      title: '中止した会（見られない）',
      startsAt: jst(now, 12, 13),
      endsAt: jst(now, 12, 15),
      area: { municipality: 'okazaki', ward: null },
      targetLevels: ['beginner'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 10,
      fee: 400,
      hostId: 'dev-host-minato',
      status: 'cancelled',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-hidden',
      title: '非表示の会（見られない）',
      startsAt: jst(now, 13, 13),
      endsAt: jst(now, 13, 15),
      area: { municipality: 'nagoya', ward: 'higashi' },
      targetLevels: ['beginner'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 10,
      fee: 400,
      hostId: 'dev-host-tsubasa',
      status: 'open',
      hidden: true,
      clientRequestId: null,
    },
    // ここから下は、利用者Bが主催する、応募者の管理を確かめるためのもの
    {
      id: 'dev-b-full',
      photos: devPhotos('dev-b-full', 'evening'),
      title: '木曜夜のミニゲーム会',
      startsAt: jst(now, 8, 19),
      endsAt: jst(now, 8, 21),
      area: { municipality: 'nagoya', ward: 'showa' },
      targetLevels: ['beginner', 'experienced'],
      kind: 'mixed',
      description: '満員ですが、承認待ちの人が残っています。',
      belongings: '室内シューズ',
      capacity: 6,
      fee: 400,
      hostId: 'dev-user-b',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    {
      id: 'dev-b-hidden',
      title: '非表示になった会（主催）',
      startsAt: jst(now, 15, 13),
      endsAt: jst(now, 15, 15),
      area: { municipality: 'nagoya', ward: 'minami' },
      targetLevels: ['beginner'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 8,
      fee: 300,
      hostId: 'dev-user-b',
      status: 'open',
      hidden: true,
      clientRequestId: null,
    },
    {
      id: 'dev-b-ended',
      title: '10日前の練習会（終了）',
      // 送信できる期間（終了の7日後まで）を過ぎた会話を確かめるため、10日前の募集にする
      startsAt: new Date(now.getTime() - 10 * DAY_MS).toISOString(),
      endsAt: new Date(now.getTime() - 10 * DAY_MS + 2 * HOUR_MS).toISOString(),
      area: { municipality: 'nagoya', ward: 'atsuta' },
      targetLevels: ['beginner'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 10,
      fee: 300,
      hostId: 'dev-user-b',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    },
    // ページ分けを確かめるための募集。ほかの募集の絞り込みの確認と混ざらないよう、豊橋市にする
    ...Array.from({ length: DEV_FILLER_EVENT_COUNT }, (_, index): DevEventRecord => ({
      id: `dev-filler-${String(index + 1).padStart(2, '0')}`,
      title: `ダミーの練習会${String(index + 1)}（ページ分けの確認用）`,
      startsAt: jst(now, 30 + index, 19),
      endsAt: jst(now, 30 + index, 21),
      area: { municipality: 'toyohashi', ward: null },
      targetLevels: ['beginner', 'experienced'],
      kind: null,
      description: null,
      belongings: null,
      capacity: 8,
      fee: 300,
      hostId: 'dev-host-haru',
      status: 'open',
      hidden: false,
      clientRequestId: null,
    })),
  ];
}

/**
 * 架空の住所。番地の形にせず、実在の場所と取り違えないようにする。
 * 住所のない募集は作らない（docs/06の4-4）ため、すべての募集に用意する。
 */
export function createDevLocations(): Map<string, EventLocation> {
  const ids = [
    'dev-beginner-afternoon',
    'dev-easy-morning',
    'dev-weekday-night',
    'dev-spike-practice',
    'dev-family-morning',
    'dev-ongoing',
    'dev-ended',
    'dev-cancelled',
    'dev-hidden',
    'dev-b-full',
    'dev-b-hidden',
    'dev-b-ended',
  ];
  const letters = 'ABCDEFGHIJKL';
  const fillers = Array.from(
    { length: DEV_FILLER_EVENT_COUNT },
    (_, index): [string, EventLocation] => [
      `dev-filler-${String(index + 1).padStart(2, '0')}`,
      { venueName: null, address: `ダミー住所F${String(index + 1)}（架空）`, note: null },
    ],
  );
  return new Map([
    ...fillers,
    ...ids.map((id, index): [string, EventLocation] => {
      const letter = letters.charAt(index);
      return [
        id,
        {
          venueName: `ダミー体育館${letter}`,
          address: `ダミー住所${letter}（架空）`,
          note: index === 0 ? 'ダミーの集合場所（架空）。入口の前に集まります。' : null,
        },
      ];
    }),
  ]);
}

/** 【開発専用】保存されている応募の形（docs/06の4-5の event_participants）。 */
export interface DevApplicationRecord {
  id: string;
  eventId: string;
  userId: string;
  /** この募集への何回目の応募か（1〜3） */
  attemptNo: number;
  status: ApplicationStatus;
  appliedAt: Date;
  /** 承認・却下の日時。キャンセル・承認取り消しの行にも残る（docs/06の4-5） */
  decidedAt: Date | null;
  cancelledAt: Date | null;
  retractedAt: Date | null;
  /** 承認を取り消した日時と理由。取り消した行だけ（docs/06の4-5） */
  revokedAt: Date | null;
  revokeReason: RevokeReason | null;
  /**
   * 本人が「応募一覧」から削除した日時（2026-11-30 ユーザーの決定）。行は消さず、本人の一覧だけから隠す。
   * 主催者の応募者一覧と、回数（合計3回・1日20件）の数え方は変えない
   */
  hiddenByUserAt?: Date | null;
}

/** 帯で選べる利用者の応募。状態ごとの表示を確かめるためのもの。 */
const NAMED_APPLICATIONS: [eventId: string, userId: string, status: ApplicationStatus][] = [
  ['dev-family-morning', 'dev-user-a', 'approved'],
  // 満員の募集で、キャンセルの後に再応募できることを確かめる
  ['dev-easy-morning', 'dev-user-a', 'cancelled'],
  // 承認を取り消された表示を確かめる（主催は利用者B）
  ['dev-b-full', 'dev-user-a', 'revoked'],
  ['dev-weekday-night', 'dev-user-a', 'pending'],
  ['dev-spike-practice', 'dev-user-a', 'rejected'],
  ['dev-ongoing', 'dev-user-a', 'approved'],
  ['dev-ended', 'dev-user-a', 'approved'],
  ['dev-hidden', 'dev-user-a', 'approved'],
  ['dev-beginner-afternoon', 'dev-member-13', 'pending'],
];

/** 人数を埋める架空の応募。名前のある応募に加えて、この数だけ作る。 */
const FILLER_APPLICATIONS: Record<string, Partial<Record<ApplicationStatus, number>>> = {
  'dev-beginner-afternoon': { approved: 9, pending: 2, rejected: 1 },
  'dev-easy-morning': { approved: 10 },
  'dev-weekday-night': { approved: 13 },
  'dev-spike-practice': { approved: 6 },
  'dev-family-morning': { approved: 9 },
  'dev-ongoing': { approved: 3, pending: 1 },
  'dev-ended': { approved: 7 },
  'dev-cancelled': { approved: 2 },
  'dev-hidden': { approved: 1 },
  'dev-b-full': { approved: 6, pending: 2 },
  'dev-b-hidden': { approved: 1, pending: 1 },
  'dev-b-ended': { approved: 5, rejected: 1 },
};

const STATUS_ORDER: ApplicationStatus[] = ['approved', 'pending', 'rejected'];

export function createDevApplications(now: Date): DevApplicationRecord[] {
  const applications: DevApplicationRecord[] = [];
  const add = (eventId: string, userId: string, status: ApplicationStatus) => {
    const index = applications.length;
    // 応募の日時は数日前からずらす。回数の上限（直近24時間）には数えない
    const appliedAt = new Date(now.getTime() - 3 * DAY_MS - index * HOUR_MS);
    const later = (hours: number) => new Date(appliedAt.getTime() + hours * HOUR_MS);
    applications.push({
      id: `dev-application-${index + 1}`,
      eventId,
      userId,
      attemptNo: 1,
      status,
      appliedAt,
      // 状態ごとの日時は docs/06の4-5の組み合わせに合わせる
      decidedAt: status === 'pending' || status === 'retracted' ? null : later(1),
      cancelledAt: status === 'cancelled' ? later(2) : null,
      retractedAt: status === 'retracted' ? later(1) : null,
      revokedAt: status === 'revoked' ? later(2) : null,
      revokeReason: status === 'revoked' ? 'not_matching' : null,
    });
  };

  for (const [eventId, userId, status] of NAMED_APPLICATIONS) add(eventId, userId, status);
  for (const [eventId, counts] of Object.entries(FILLER_APPLICATIONS)) {
    let next = 0;
    for (const status of STATUS_ORDER) {
      for (let i = 0; i < (counts[status] ?? 0); i += 1) {
        const userId = DEV_MEMBER_IDS[next];
        if (!userId) throw new Error(`${eventId} の応募者が足りません。`);
        add(eventId, userId, status);
        next += 1;
      }
    }
  }
  return applications;
}
