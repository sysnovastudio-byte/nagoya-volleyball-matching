import type { EventFilter } from './eventFilter';
import type { ApplicationStatus } from '../applications/types';

/**
 * 募集の状態（docs/06の5-12）。一覧には受付中・満員・締切だけが出る。
 * 終了・中止は、主催者と応募したことがある人にだけ返す（DB-08）。非表示は状態として返さない。
 */
export type EventState = 'open' | 'full' | 'closed' | 'ongoing' | 'ended' | 'cancelled';

export type TargetLevel = 'inexperienced' | 'beginner' | 'experienced';

/** 募集の種別（docs/11の2-1、docs/06の4-19）。任意で、未選択は null。種別での絞り込みは作らない。 */
export type EventKind = 'men' | 'women' | 'mixed';

/**
 * 愛知県の市町村（docs/11の2-1、docs/06の4-19）。並びは全国地方公共団体コードの順。
 * 名古屋市は区まで選ぶ（NagoyaWard）。
 */
export type Municipality =
  | 'nagoya'
  | 'toyohashi'
  | 'okazaki'
  | 'ichinomiya'
  | 'seto'
  | 'handa'
  | 'kasugai'
  | 'toyokawa'
  | 'tsushima'
  | 'hekinan'
  | 'kariya'
  | 'toyota'
  | 'anjo'
  | 'nishio'
  | 'gamagori'
  | 'inuyama'
  | 'tokoname'
  | 'konan'
  | 'komaki'
  | 'inazawa'
  | 'shinshiro'
  | 'tokai'
  | 'obu'
  | 'chita'
  | 'chiryu'
  | 'owariasahi'
  | 'takahama'
  | 'iwakura'
  | 'toyoake'
  | 'nisshin'
  | 'tahara'
  | 'aisai'
  | 'kiyosu'
  | 'kitanagoya'
  | 'yatomi'
  | 'miyoshi'
  | 'ama'
  | 'nagakute'
  | 'togo'
  | 'toyoyama'
  | 'oguchi'
  | 'fuso'
  | 'oharu'
  | 'kanie'
  | 'tobishima'
  | 'agui'
  | 'higashiura'
  | 'minamichita'
  | 'mihama'
  | 'taketoyo'
  | 'kota'
  | 'shitara'
  | 'toei'
  | 'toyone';

/** 名古屋市の16区。 */
export type NagoyaWard =
  | 'chikusa'
  | 'higashi'
  | 'kita'
  | 'nishi'
  | 'nakamura'
  | 'naka'
  | 'showa'
  | 'mizuho'
  | 'atsuta'
  | 'nakagawa'
  | 'minato'
  | 'minami'
  | 'moriyama'
  | 'midori'
  | 'meito'
  | 'tempaku';

/** 開催地。名古屋市の場合だけ区を持ち、ほかの市町村では区を持たない（docs/11の2-1）。 */
export type EventArea =
  | { municipality: 'nagoya'; ward: NagoyaWard }
  | { municipality: Exclude<Municipality, 'nagoya'>; ward: null };

/**
 * 未ログインにも公開する募集の情報（docs/03のFR-05、docs/11の2-1）。
 * 開催場所住所・主催者のID・連絡先は、この型に加えない。住所は getLocation で別に取得する。
 */
export interface PublicEvent {
  id: string;
  title: string;
  startsAt: string;
  endsAt: string;
  area: EventArea;
  targetLevels: TargetLevel[];
  kind: EventKind | null;
  description: string | null;
  belongings: string | null;
  capacity: number;
  remaining: number;
  fee: number;
  hostNickname: string;
  state: EventState;
  /** 1枚目の写真の小さい版（一覧のカードに示す）。写真がない場合は null。2026-11-30 ユーザーの決定 */
  thumbnailUrl: string | null;
}

/**
 * 募集の写真（2026-11-30 ユーザーの決定）。1件に3枚まで。人物も可で、載せる人が写っている人の同意を確かめる。
 * url は表示用。本番は非公開バケットの期限付きURL、開発用のダミーは画面の中だけのURL。
 */
export interface EventPhoto {
  id: string;
  url: string;
  width: number;
  height: number;
  /** 小さい版（長い辺320px）の表示用のURL */
  thumbnailUrl: string;
}

/** 縮小した写真の1つの大きさ。 */
export interface ResizedPhoto {
  blob: Blob;
  width: number;
  height: number;
  /** 入力の確認に示す、画面の中だけのURL */
  previewUrl: string;
}

/** 募集詳細。公開する情報に、見ている人との関係だけを加える。 */
export interface EventDetail extends PublicEvent {
  /** サークルのホームページ（任意、https だけ）。2026-11-30 ユーザーの決定 */
  websiteUrl: string | null;
  /** 写真。並び順のとおり。ない場合は空 */
  photos: EventPhoto[];
  /** 見ている人が主催者か。判定は取得の窓口が行い、画面はIDを扱わない */
  isHost: boolean;
  /** 見ている人の最新の応募。未応募・主催者・未ログインは null */
  myApplication: {
    id: string;
    status: ApplicationStatus;
    /** キャンセル・取り下げの後で、応募が合計3回に達していない（docs/11の2-2） */
    canReapply: boolean;
  } | null;
  /** 主催者だけに返す、応募の人数。主催者以外は null */
  hostSummary: { approvedCount: number; pendingCount: number } | null;
}

/**
 * 主催した募集（docs/06の6-5の get_my_events）。非表示の募集は開催日時だけ（docs/11の4-4）。
 * 非表示の募集にもIDを返す。主催者が自分の一覧から削除するときに使う（2026-11-30 ユーザーの決定）。
 * 自分が作った募集のIDのため、主催者に知られて困る情報ではない。画面はIDで詳細へ移らない。
 */
export type MyEvent =
  | {
      hidden: false;
      id: string;
      title: string;
      startsAt: string;
      endsAt: string;
      state: EventState;
      capacity: number;
      approvedCount: number;
      pendingCount: number;
    }
  | { hidden: true; id: string; startsAt: string; endsAt: string };

/** 承認された人と主催者だけに見せる情報（docs/06の4-4）。 */
export interface EventLocation {
  venueName: string | null;
  address: string;
  note: string | null;
}

/** 募集一覧の1ページ（2026-11-30 ユーザーの決定：1ページ10件）。 */
export interface EventListResult {
  items: PublicEvent[];
  /** 条件に合う募集の総数。ページの数を出すために使う */
  total: number;
}

export interface EventListQuery {
  filter?: EventFilter;
  /** 1から数えるページ。範囲の外は、空の items と総数を返す */
  page?: number;
}

/**
 * 載せる前に、画面で縮小して位置情報など（EXIF）を消した写真。
 * 元のファイルは送らない（docs/06の7章）。
 */
export interface EventPhotoUpload extends ResizedPhoto {
  /** 画面の中の識別。並べ替え・取り除くときに使う */
  key: string;
  /** 保存は JPEG だけ（2026-11-30 ユーザーの決定）。PNG・WebP も JPEG に描き直す */
  contentType: 'image/jpeg';
  /** 一覧のカード用の小さい版。長い辺320px */
  thumbnail: ResizedPhoto;
}

/** 募集の作成で送る内容（docs/11の2-1・3-3）。主催者のIDは送らない。 */
export interface CreateEventInput {
  /** 二重送信の防止（docs/06の4-3の client_request_id）。同じ値の作成は1件にまとめる */
  clientRequestId: string;
  title: string;
  startsAt: string;
  endsAt: string;
  area: EventArea;
  targetLevels: TargetLevel[];
  kind: EventKind | null;
  description: string | null;
  belongings: string | null;
  capacity: number;
  fee: number;
  location: EventLocation;
  /** サークルのホームページ。https だけ（2026-11-30 ユーザーの決定） */
  websiteUrl: string | null;
  /** 写真。3枚まで */
  photos: EventPhotoUpload[];
  /** 「写っている人の同意を得ています」。写真があるときは必須 */
  photoConsent: boolean;
}

/** 中止を断る理由。 */
export type CancelEventRejection =
  /** ない、主催者でない、非表示 */
  | 'notFound'
  /** 開催開始後、またはすでに中止した */
  | 'notCancellable';

export type CancelEventResult =
  { status: 'cancelled' } | { status: 'rejected'; reason: CancelEventRejection };

/** 「募集一覧」からの削除を断る理由。notFound：ない・主催者でない・削除済み。notHideable：終わっておらず、非表示でもない */
export type HideMyEventRejection = 'notFound' | 'notHideable';

export type HideMyEventResult =
  { status: 'done' } | { status: 'rejected'; reason: HideMyEventRejection };

/** 作成を断る理由。画面は理由に応じて案内する。 */
export type CreateEventRejection = 'notLoggedIn' | 'profileRequired' | 'rateLimited' | 'invalid';

/**
 * 写真の保存を断る理由。募集は作成済みで、やり直しても通らない（MVP には編集がなく、後から写真を足せない）。
 * notAllowed：開催の開始の後・中止の後など、limit：3枚を超える、invalidPhoto：形式・大きさ
 */
export type PhotoRejection = 'notAllowed' | 'limit' | 'invalidPhoto';

export type CreateEventResult =
  | { status: 'created'; eventId: string }
  | { status: 'rejected'; reason: CreateEventRejection }
  /** 募集は作成済み。写真のうち、断られたもの以降は保存していない */
  | { status: 'photoRejected'; eventId: string; reason: PhotoRejection };

/**
 * 募集の取得・作成の窓口。画面はこの形だけに依存する。
 * 見ている人は、窓口が内部でログイン状態から決める。画面から利用者のIDを渡さない。
 * 将来は、docs/06の6-5の関数（list_events・get_event・create_event・get_my_events・cancel_event）を
 * 呼ぶ実装に置き換える。
 */
export interface EventRepository {
  /**
   * 開催前の募集を、開催日時の順に1ページ（10件）ずつ返す。条件（EVT-05）を渡すと、合う募集だけを返す。
   * 本番は list_events の件数と位置の引数（docs/13の PR 3）に対応する。
   */
  listEvents(query?: EventListQuery): Promise<EventListResult>;
  /** 見られる募集を返す。ない場合と、見られない場合は、どちらも null を返す。 */
  getEvent(id: string): Promise<EventDetail | null>;
  /** 開催場所住所。見てよい人（主催者と承認済みの参加者、docs/06の5-4）以外には null を返す。 */
  getLocation(eventId: string): Promise<EventLocation | null>;
  /** 募集と住所を作成する。通信の失敗は例外、条件による拒否は結果で返す。 */
  createEvent(input: CreateEventInput): Promise<CreateEventResult>;
  /** 自分が主催した募集。終了・中止・非表示も含め、開催日時の順に返す。未ログインは空を返す。 */
  getMyEvents(): Promise<MyEvent[]>;
  /**
   * 自分が主催する募集を中止する（CND-03、docs/06の6-5の cancel_event）。開催開始前だけで、元に戻せない。
   * 承認待ち・承認済みの人へ通知する。応募の状態は変えない（docs/06の5-12）
   */
  cancelEvent(eventId: string): Promise<CancelEventResult>;
  /**
   * 終わった募集（終了・中止）と非表示になった募集を、主催者の「募集一覧」から削除する（2026-11-30 ユーザーの決定）。
   * 行は消さず、主催者の一覧から隠す。応募した人の記録・募集詳細は変わらない。本番は docs/13の PR 3
   */
  hideMyEvent(eventId: string): Promise<HideMyEventResult>;
  /**
   * 募集したことがあるか。募集一覧から削除した募集・非表示の募集も数える（2026-11-30 ユーザーの決定）。
   * ホームの「募集を作る」を大きなボタンにするかの表示だけに使う。未ログインは false
   */
  hasHostedEvents(): Promise<boolean>;
  /**
   * 写真の表示用のURLを取り直す（期限付きURLの期限が切れたときなど）。取り直せない・取り直す必要がない場合は null。
   * 見てよいかの判定は、取り直すときにも Storage のポリシーが行う
   */
  refreshPhotoUrl(url: string): Promise<string | null>;
}
