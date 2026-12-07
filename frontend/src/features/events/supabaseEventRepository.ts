import { FunctionsHttpError, type SupabaseClient } from '@supabase/supabase-js';
import { EVENT_LIMITS } from './eventRules';
import { PhotoUploadError } from './photoUploadError';
import { EMPTY_FILTER } from './eventFilter';
import type {
  CreateEventRejection,
  EventArea,
  EventDetail,
  EventKind,
  EventPhoto,
  EventRepository,
  EventState,
  MyEvent,
  PhotoRejection,
  PublicEvent,
  TargetLevel,
} from './types';
import type { ApplicationStatus } from '../applications/types';

const PHOTO_BUCKET = 'event-photos';
/**
 * 写真の期限付きURLの有効時間（秒）。作った後は権限を確かめないため短くする（docs/06 の7-1）。
 * shortcut: 値は仮（10分）。docs に数値がないため、ユーザーの決定で直す
 */
const SIGNED_URL_SECONDS = 600;
/**
 * Edge Function upload-event-photo が返すコードのうち、やり直しても通らないもの（supabase/functions/upload-event-photo）。
 * 載せていないコード（認証・通信・サーバーの失敗）は、やり直せる失敗として扱う
 */
const PHOTO_REJECTIONS: Record<string, PhotoRejection> = {
  photo_not_allowed: 'notAllowed',
  event_not_found: 'notAllowed',
  photo_limit: 'limit',
  file_too_large: 'invalidPhoto',
  image_too_large: 'invalidPhoto',
  not_jpeg: 'invalidPhoto',
  invalid_jpeg: 'invalidPhoto',
  invalid_photo: 'invalidPhoto',
  missing_file: 'invalidPhoto',
};

/** get_my_events の1回の上限（20_events.sql） */
const MY_EVENTS_PAGE = 50;

/** list_events・get_event の共通の列（supabase/schemas/20_events.sql）。 */
interface EventRow {
  id: string;
  title: string;
  starts_at: string;
  ends_at: string;
  municipality: string;
  ward: string | null;
  target_levels: TargetLevel[];
  kind: EventKind | null;
  description: string | null;
  belongings: string | null;
  capacity: number;
  remaining: number;
  fee: number;
  host_nickname: string | null;
  state: EventState;
}

interface ListRow extends EventRow {
  thumbnail_path: string | null;
  total_count: number;
}

interface PhotoRow {
  id: string;
  storage_path: string;
  width: number;
  height: number;
  thumbnail_path: string;
}

interface DetailRow extends EventRow {
  website_url: string | null;
  is_hidden: boolean;
  is_host: boolean;
  my_application_id: string | null;
  my_application_status: ApplicationStatus | null;
  my_can_reapply: boolean;
  approved_count: number | null;
  pending_count: number | null;
  photos: PhotoRow[];
}

interface MyEventRow {
  id: string;
  is_hidden: boolean;
  title: string | null;
  starts_at: string;
  ends_at: string;
  state: EventState | null;
  capacity: number | null;
  approved_count: number | null;
  pending_count: number | null;
}

/** DB の失敗のコード（P0001 の message）を、画面の断る理由に変える（docs/13 の4-1）。 */
const CREATE_REJECTIONS: Record<string, CreateEventRejection> = {
  auth_required: 'notLoggedIn',
  not_allowed: 'notLoggedIn',
  agreement_required: 'notLoggedIn',
  profile_required: 'profileRequired',
  rate_limited: 'rateLimited',
  invalid_event: 'invalid',
  event_in_past: 'invalid',
  event_too_far: 'invalid',
};

const toPublicEvent = (row: EventRow, thumbnailUrl: string | null): PublicEvent => ({
  id: row.id,
  title: row.title,
  startsAt: row.starts_at,
  endsAt: row.ends_at,
  area: { municipality: row.municipality, ward: row.ward } as EventArea,
  targetLevels: row.target_levels,
  kind: row.kind,
  description: row.description,
  belongings: row.belongings,
  capacity: row.capacity,
  remaining: row.remaining,
  fee: row.fee,
  // 主催者が退会した募集は、名前がない
  hostNickname: row.host_nickname ?? '',
  state: row.state,
  thumbnailUrl,
});

/** 関数の失敗（P0001）の message。それ以外の失敗は null。 */
const codeOf = (error: { code?: string; message: string }) =>
  error.code === 'P0001' ? error.message : null;

export function createSupabaseEventRepository(client: SupabaseClient): EventRepository {
  const rpc = async <T>(name: string, args?: Record<string, unknown>) => {
    const result = await client.rpc(name, args);
    if (result.error) throw result.error;
    return result.data as T;
  };

  const signedIn = async () => {
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    return data.session !== null;
  };

  /** 置き場所ごとの期限付きURL。作れなかったもの（見られない・ない）は結果に含めない。 */
  const signUrls = async (paths: string[]) => {
    const urls = new Map<string, string>();
    if (paths.length === 0) return urls;
    const { data, error } = await client.storage
      .from(PHOTO_BUCKET)
      .createSignedUrls(paths, SIGNED_URL_SECONDS);
    if (error) throw error;
    for (const item of data) {
      if (item.path && item.signedUrl && !item.error) urls.set(item.path, item.signedUrl);
    }
    return urls;
  };

  const getEventRow = async (id: string) => {
    try {
      return (await rpc<DetailRow[]>('get_event', { p_event_id: id }))[0] ?? null;
    } catch (error) {
      // ID の形でない値（22P02）は、ない募集と同じ
      if (error instanceof Object && 'code' in error && error.code === '22P02') return null;
      throw error;
    }
  };

  const getEvent = async (id: string): Promise<EventDetail | null> => {
    const row = await getEventRow(id);
    // 非表示の募集は、詳細を見せない（応募・募集の管理で開催日時だけを示す。docs/11 の4-4）
    if (!row || row.is_hidden) return null;
    const urls = await signUrls(row.photos.flatMap((p) => [p.storage_path, p.thumbnail_path]));
    const photos = row.photos.flatMap((photo): EventPhoto[] => {
      const url = urls.get(photo.storage_path);
      const thumbnailUrl = urls.get(photo.thumbnail_path);
      return url && thumbnailUrl
        ? [{ id: photo.id, url, width: photo.width, height: photo.height, thumbnailUrl }]
        : [];
    });
    return {
      ...toPublicEvent(row, photos[0]?.thumbnailUrl ?? null),
      websiteUrl: row.website_url,
      photos,
      isHost: row.is_host,
      myApplication:
        row.my_application_id && row.my_application_status
          ? {
              id: row.my_application_id,
              status: row.my_application_status,
              canReapply: row.my_can_reapply,
            }
          : null,
      hostSummary: row.is_host
        ? { approvedCount: row.approved_count ?? 0, pendingCount: row.pending_count ?? 0 }
        : null,
    };
  };

  /**
   * 写真を1枚ずつ Edge Function で置く。置いた順が並び順になる。
   * やり直しても通らない失敗は理由を返し、通信の失敗などは PhotoUploadError にする。
   */
  const uploadPhoto = async (
    eventId: string,
    photo: { blob: Blob; thumbnail: { blob: Blob } },
  ): Promise<PhotoRejection | null> => {
    const form = new FormData();
    form.set('event_id', eventId);
    form.set('consent', 'true');
    form.set('photo', photo.blob, 'photo.jpg');
    form.set('thumbnail', photo.thumbnail.blob, 'thumbnail.jpg');
    const result = await client.functions.invoke<unknown>('upload-event-photo', { body: form });
    const error: unknown = result.error;
    if (!error) return null;
    if (error instanceof FunctionsHttpError) {
      const body: unknown = await (error.context as Response).json().catch(() => null);
      const code = body instanceof Object && 'error' in body ? String(body.error) : '';
      const reason = PHOTO_REJECTIONS[code];
      if (reason) return reason;
    }
    throw new PhotoUploadError(error);
  };

  return {
    listEvents: async ({ filter = EMPTY_FILTER, page = 1 } = {}) => {
      const pageSize = EVENT_LIMITS.pageSize;
      const list = (offset: number) =>
        rpc<ListRow[]>('list_events', {
          p_date_from: filter.dateFrom,
          p_date_to: filter.dateTo,
          p_municipality: filter.municipality,
          p_ward: filter.municipality === 'nagoya' ? filter.ward : null,
          p_availability: filter.availability,
          p_limit: pageSize,
          p_offset: offset,
        });
      let rows = await list((Math.max(1, Math.floor(page)) - 1) * pageSize);
      let total = rows[0]?.total_count;
      if (total === undefined) {
        // 範囲の外のページは行も総数も返らないため、最初のページを取り直して総数を得る（docs/13 の8-1 の #6）
        if (page > 1) total = (await list(0))[0]?.total_count;
        rows = [];
      }
      const urls = await signUrls(rows.flatMap((row) => row.thumbnail_path ?? []));
      return {
        items: rows.map((row) =>
          toPublicEvent(row, row.thumbnail_path ? (urls.get(row.thumbnail_path) ?? null) : null),
        ),
        total: Number(total ?? 0),
      };
    },

    getEvent,

    getLocation: async (eventId) => {
      // 未ログインは読めない（RLS は authenticated だけ）
      if (!(await signedIn())) return null;
      const { data, error } = await client
        .from('event_locations')
        .select('venue_name, address, note')
        .eq('event_id', eventId)
        .maybeSingle<{ venue_name: string | null; address: string; note: string | null }>();
      if (error) {
        if (error.code === '22P02') return null;
        throw error;
      }
      return data ? { venueName: data.venue_name, address: data.address, note: data.note } : null;
    },

    createEvent: async (input) => {
      // 写真の同意は、募集を作る前に確かめる（作った後に断ると、写真のない募集が残る）
      if (input.photos.length > 0 && !input.photoConsent) {
        return { status: 'rejected', reason: 'invalid' };
      }
      let eventId: string;
      try {
        eventId = await rpc<string>('create_event', {
          p_client_request_id: input.clientRequestId,
          p_title: input.title,
          p_starts_at: input.startsAt,
          p_ends_at: input.endsAt,
          p_municipality: input.area.municipality,
          p_ward: input.area.ward,
          p_target_levels: input.targetLevels,
          p_kind: input.kind,
          p_description: input.description,
          p_belongings: input.belongings,
          p_capacity: input.capacity,
          p_fee: input.fee,
          p_website_url: input.websiteUrl,
          p_venue_name: input.location.venueName,
          p_address: input.location.address,
          p_note: input.location.note,
        });
      } catch (error) {
        const reason =
          error instanceof Object && 'message' in error && 'code' in error
            ? CREATE_REJECTIONS[codeOf(error as { code: string; message: string }) ?? '']
            : undefined;
        if (reason) return { status: 'rejected', reason };
        throw error;
      }
      if (input.photos.length > 0) {
        // 同じ送信をやり直したとき（写真の途中の失敗の後）は、置き済みの枚数の次から置く。
        // 作成は clientRequestId で同じ募集にまとまる
        const placed = (await getEventRow(eventId))?.photos.length ?? 0;
        for (const photo of input.photos.slice(placed)) {
          const reason = await uploadPhoto(eventId, photo);
          if (reason) return { status: 'photoRejected', eventId, reason };
        }
      }
      return { status: 'created', eventId };
    },

    getMyEvents: async () => {
      if (!(await signedIn())) return [];
      const rows: MyEventRow[] = [];
      for (;;) {
        const page = await rpc<MyEventRow[]>('get_my_events', {
          p_limit: MY_EVENTS_PAGE,
          p_offset: rows.length,
        });
        rows.push(...page);
        if (page.length < MY_EVENTS_PAGE) break;
      }
      return rows.map((row): MyEvent =>
        row.is_hidden
          ? { hidden: true, id: row.id, startsAt: row.starts_at, endsAt: row.ends_at }
          : {
              hidden: false,
              id: row.id,
              title: row.title ?? '',
              startsAt: row.starts_at,
              endsAt: row.ends_at,
              state: row.state ?? 'ended',
              capacity: row.capacity ?? 0,
              approvedCount: Number(row.approved_count ?? 0),
              pendingCount: Number(row.pending_count ?? 0),
            },
      );
    },

    cancelEvent: async (eventId) => {
      const { error } = await client.rpc('cancel_event', { p_event_id: eventId });
      if (!error) return { status: 'cancelled' };
      const code = codeOf(error);
      if (code === 'not_cancellable') return { status: 'rejected', reason: 'notCancellable' };
      if (code === 'event_not_found' || error.code === '22P02')
        return { status: 'rejected', reason: 'notFound' };
      throw error;
    },

    hideMyEvent: async (eventId) => {
      const { error } = await client.rpc('hide_my_event', { p_event_id: eventId });
      if (!error) return { status: 'done' };
      const code = codeOf(error);
      if (code === 'not_hideable') return { status: 'rejected', reason: 'notHideable' };
      if (code === 'event_not_found' || error.code === '22P02')
        return { status: 'rejected', reason: 'notFound' };
      throw error;
    },

    hasHostedEvents: async () => {
      if (!(await signedIn())) return false;
      try {
        return await rpc<boolean>('has_hosted_events');
      } catch (error) {
        // 管理者・停止中は、募集したことがない扱い（表示の切り替えだけに使う）
        if (error instanceof Object && 'message' in error && error.message === 'not_allowed')
          return false;
        throw error;
      }
    },

    refreshPhotoUrl: async (url) => {
      // 期限付きURLの形：…/storage/v1/object/sign/event-photos/<置き場所>?token=…
      const path = /\/storage\/v1\/object\/sign\/event-photos\/([^?]+)/.exec(url)?.[1];
      if (!path) return null;
      const { data, error } = await client.storage
        .from(PHOTO_BUCKET)
        .createSignedUrl(decodeURIComponent(path), SIGNED_URL_SECONDS);
      return error ? null : data.signedUrl;
    },
  };
}
