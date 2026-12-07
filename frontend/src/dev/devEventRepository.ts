import { MAX_ATTEMPTS } from '../features/applications/types';
import { EMPTY_FILTER, matchesFilter } from '../features/events/eventFilter';
import { checkEventInput, EVENT_LIMITS } from '../features/events/eventRules';
import type {
  EventDetail,
  EventRepository,
  EventState,
  MyEvent,
  PublicEvent,
} from '../features/events/types';
import {
  findDevMember,
  countApplications,
  devEventState,
  findDevUser,
  type DevDatabase,
} from './devDatabase';
import type { DevEventRecord } from './devEvents';
import { notifyEventCancelled } from './devNotifications';
import type { DevSession } from './devSession';
import { markDevModule } from './marker';

markDevModule('DEV-ONLY-DUMMY-DATA:devEventRepository');

interface DevEventRepositoryOptions {
  db: DevDatabase;
  session: DevSession;
  now?: () => Date;
  pageSize?: number;
}

const DAY_MS = 24 * 60 * 60 * 1000;

/** 誰でも詳細を見られる状態（docs/06の5-12）。 */
const PUBLIC_STATES: readonly EventState[] = ['open', 'full', 'closed', 'ongoing'];

/**
 * 【開発専用】画面の動作を確かめるための実装。
 * **ここでの判定（定員・回数・住所の公開範囲など）は画面の確認用であり、権限の確認にはならない。**
 * 本番では、同じ条件をDB関数とRLSで強制する（docs/06の5章・6章）。
 */
export function createDevEventRepository({
  db,
  session,
  now = () => new Date(),
  pageSize = EVENT_LIMITS.pageSize,
}: DevEventRepositoryOptions): EventRepository {
  const hostNickname = (record: DevEventRecord) =>
    findDevUser(db, record.hostId)?.profile?.nickname ?? '';

  /** 公開する項目だけを書き出す。項目が増えても、意図せず公開しないため。 */
  const toPublicEvent = (record: DevEventRecord, state: EventState): PublicEvent => ({
    id: record.id,
    title: record.title,
    startsAt: record.startsAt,
    endsAt: record.endsAt,
    area: record.area,
    targetLevels: record.targetLevels,
    kind: record.kind,
    description: record.description,
    belongings: record.belongings,
    capacity: record.capacity,
    remaining: record.capacity - countApplications(db, record.id, 'approved'),
    fee: record.fee,
    hostNickname: hostNickname(record),
    state,
    // 一覧のカードには、1枚目の小さい版だけを示す（2026-11-30 ユーザーの決定）
    thumbnailUrl: record.photos?.[0]?.thumbnailUrl ?? null,
  });

  /** ログインしている人。判定は表示の確認用に簡略化している（docs/06の6-3）。 */
  // 一般の操作ができる人だけ。管理者・利用停止中の人は、未ログインと同じに扱う
  const currentUser = () => findDevMember(db, session.getUserId());

  /** 見ている人の応募。古い順。 */
  const myApplications = (eventId: string, userId: string | undefined) =>
    db.applications
      .filter((application) => application.eventId === eventId && application.userId === userId)
      .sort((a, b) => a.attemptNo - b.attemptNo);

  /** 見ている人の、最新の応募。 */
  const myApplication = (eventId: string, userId: string | undefined) =>
    myApplications(eventId, userId).at(-1);

  return {
    listEvents: ({ filter = EMPTY_FILTER, page = 1 } = {}) => {
      const current = now();
      const upcoming = db.events
        .flatMap((record) => {
          const state = devEventState(db, record, current);
          return (state === 'open' || state === 'full' || state === 'closed') &&
            matchesFilter({ startsAt: record.startsAt, area: record.area, state }, filter)
            ? [toPublicEvent(record, state)]
            : [];
        })
        .sort((a, b) => a.startsAt.localeCompare(b.startsAt) || a.id.localeCompare(b.id));
      // 本番の list_events の件数と位置（offset）に合わせる。範囲の外は空
      const start = (Math.max(1, Math.floor(page)) - 1) * pageSize;
      const items = upcoming.slice(start, start + pageSize);
      return Promise.resolve({ items, total: upcoming.length });
    },

    getEvent: (id) => {
      const record = db.events.find((event) => event.id === id);
      if (!record) return Promise.resolve(null);
      const state = devEventState(db, record, now());
      // 非表示の募集は、応募・募集の管理で開催日時だけを示す（docs/11の4-4）。詳細は見せない
      if (state === 'hidden') return Promise.resolve(null);

      const userId = currentUser()?.id;
      const isHost = record.hostId === userId;
      const applications = myApplications(record.id, userId);
      const application = applications.at(-1);
      // 終了・中止は、主催者と応募したことがある人だけ（DB-08）
      if (!PUBLIC_STATES.includes(state) && !isHost && !application) {
        return Promise.resolve(null);
      }
      const detail: EventDetail = {
        ...toPublicEvent(record, state),
        websiteUrl: record.websiteUrl ?? null,
        photos: (record.photos ?? []).map((photo) => ({ ...photo })),
        isHost,
        myApplication: application
          ? {
              id: application.id,
              status: application.status,
              // キャンセル・取り下げの後だけ、合計3回まで再応募できる（docs/11の2-2）
              canReapply:
                (application.status === 'cancelled' || application.status === 'retracted') &&
                applications.length < MAX_ATTEMPTS,
            }
          : null,
        hostSummary: isHost
          ? {
              approvedCount: countApplications(db, record.id, 'approved'),
              pendingCount: countApplications(db, record.id, 'pending'),
            }
          : null,
      };
      return Promise.resolve(detail);
    },

    getLocation: (eventId) => {
      // docs/06の5-4。主催者は非表示でなければ見られ、参加者は承認済みで終了日時まで見られる
      const user = currentUser();
      const record = db.events.find((event) => event.id === eventId);
      if (!user || !record || record.hidden) return Promise.resolve(null);
      const isHost = record.hostId === user.id;
      const isApprovedParticipant =
        record.status !== 'cancelled' &&
        now() <= new Date(record.endsAt) &&
        myApplication(record.id, user.id)?.status === 'approved';
      if (!isHost && !isApprovedParticipant) return Promise.resolve(null);
      const location = db.locations.get(eventId);
      return Promise.resolve(location ? { ...location } : null);
    },

    createEvent: (input) => {
      const user = currentUser();
      if (!user) return Promise.resolve({ status: 'rejected', reason: 'notLoggedIn' });
      if (!user.profile) return Promise.resolve({ status: 'rejected', reason: 'profileRequired' });

      // 同じ送信の繰り返しは、作成済みの募集を返す（docs/06の4-3）
      const duplicate = db.events.find(
        (event) => event.hostId === user.id && event.clientRequestId === input.clientRequestId,
      );
      if (duplicate) return Promise.resolve({ status: 'created', eventId: duplicate.id });

      const current = now();
      const recent = db.eventCreations.filter(
        (creation) =>
          creation.userId === user.id && current.getTime() - creation.at.getTime() < DAY_MS,
      );
      if (recent.length >= EVENT_LIMITS.dailyCreateLimit) {
        return Promise.resolve({ status: 'rejected', reason: 'rateLimited' });
      }
      if (Object.keys(checkEventInput(input, current)).length > 0) {
        return Promise.resolve({ status: 'rejected', reason: 'invalid' });
      }

      const id = `dev-created-${db.eventCreations.length + 1}`;
      db.events.push({
        id,
        hostId: user.id,
        title: input.title,
        startsAt: input.startsAt,
        endsAt: input.endsAt,
        area: input.area,
        targetLevels: [...input.targetLevels],
        kind: input.kind,
        description: input.description,
        belongings: input.belongings,
        capacity: input.capacity,
        fee: input.fee,
        status: 'open',
        hidden: false,
        clientRequestId: input.clientRequestId,
        websiteUrl: input.websiteUrl,
        // 【開発専用】写真は画面の中だけで持つ。ブラウザ・サーバーには保存しない
        photos: input.photos.map((photo, index) => ({
          id: `${id}-photo-${String(index + 1)}`,
          url: photo.previewUrl,
          width: photo.width,
          height: photo.height,
          thumbnailUrl: photo.thumbnail.previewUrl,
        })),
      });
      db.locations.set(id, { ...input.location });
      db.eventCreations.push({ userId: user.id, at: current });
      return Promise.resolve({ status: 'created', eventId: id });
    },

    cancelEvent: (eventId) => {
      const user = currentUser();
      const record = db.events.find((event) => event.id === eventId);
      // 他人の募集・非表示の募集は、ない場合と同じに扱う
      if (!user || !record || record.hostId !== user.id || record.hidden) {
        return Promise.resolve({ status: 'rejected', reason: 'notFound' });
      }
      const current = now();
      const state = devEventState(db, record, current);
      // 開催開始前だけ。中止は元に戻せない（docs/11の2-1）
      if (state !== 'open' && state !== 'full' && state !== 'closed') {
        return Promise.resolve({ status: 'rejected', reason: 'notCancellable' });
      }
      record.status = 'cancelled';
      // 承認待ち・承認済みの人へ1件ずつ通知する（NTF-04）。応募の状態は変えない
      notifyEventCancelled(db, record, current);
      return Promise.resolve({ status: 'cancelled' });
    },
    // 【開発専用】写真は画面の中だけのURLで、期限が切れない
    refreshPhotoUrl: () => Promise.resolve(null),
    // 募集一覧から削除した募集・非表示の募集も数える
    hasHostedEvents: () => {
      const user = currentUser();
      return Promise.resolve(!!user && db.events.some((record) => record.hostId === user.id));
    },
    // 終わった募集（終了・中止）と、管理者が非表示にした募集だけ
    hideMyEvent: (eventId) => {
      const user = currentUser();
      const record = db.events.find(
        (item) => item.id === eventId && item.hostId === user?.id && !item.hiddenByHostAt,
      );
      if (!record) return Promise.resolve({ status: 'rejected', reason: 'notFound' });
      const current = now();
      const state = devEventState(db, record, current);
      if (state !== 'ended' && state !== 'cancelled' && state !== 'hidden') {
        return Promise.resolve({ status: 'rejected', reason: 'notHideable' });
      }
      record.hiddenByHostAt = current;
      return Promise.resolve({ status: 'done' });
    },

    getMyEvents: () => {
      const user = currentUser();
      if (!user) return Promise.resolve([]);
      const current = now();
      const events = db.events
        .filter((record) => record.hostId === user.id && !record.hiddenByHostAt)
        .sort((a, b) => a.startsAt.localeCompare(b.startsAt) || a.id.localeCompare(b.id))
        .map((record): MyEvent => {
          const state = devEventState(db, record, current);
          // 非表示の募集は、開催日時だけを返す（docs/06の5-12）
          if (state === 'hidden') {
            return {
              hidden: true,
              id: record.id,
              startsAt: record.startsAt,
              endsAt: record.endsAt,
            };
          }
          return {
            hidden: false,
            id: record.id,
            title: record.title,
            startsAt: record.startsAt,
            endsAt: record.endsAt,
            state,
            capacity: record.capacity,
            approvedCount: countApplications(db, record.id, 'approved'),
            pendingCount: countApplications(db, record.id, 'pending'),
          };
        });
      return Promise.resolve(events);
    },
  };
}
