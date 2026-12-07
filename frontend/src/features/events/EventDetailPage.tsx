import { useState, type ReactNode } from 'react';
import { Link, useLocation, useParams } from 'react-router';
import { useToast } from '../../app/toastContext';
import { StartConversationButton } from '../conversations/StartConversationButton';
import { useFlashToast } from '../../app/useFlashToast';
import { NotFoundPage } from '../../app/NotFoundPage';
import { useDocumentTitle } from '../../app/useDocumentTitle';
import { Badge } from '../../components/ui/Badge';
import { Button, ButtonLink } from '../../components/ui/Button';
import { StatusMessage } from '../../components/ui/StatusMessage';
import { ApplicationStatusBadge } from '../applications/ApplicationStatusBadge';
import {
  canChangeOwnApplication,
  OwnApplicationActions,
} from '../applications/OwnApplicationActions';
import { useApplicationRepository } from '../applications/repositoryContext';
import { MAX_ATTEMPTS, type ApplyRejection } from '../applications/types';
import { loginPath } from '../auth/loginRedirect';
import { restrictedReason } from '../auth/RestrictedNotice';
import { isMemberViewer, useViewer } from '../auth/sessionContext';
import { CancelEventAction } from './CancelEventAction';
import { EventStateBadge } from './EventStateBadge';
import { PhotoSlider } from './PhotoSlider';
import { websiteDomain } from './eventRules';
import { areaLabel, formatDateTimeRange, formatFee, kindLabel, levelsLabel } from './format';
import type {
  EventDetail as EventDetailData,
  EventState,
  PhotoRejection,
  PublicEvent,
} from './types';
import { useEvent } from './useEvent';
import { useEventLocation } from './useEventLocation';

/** 作成の直後に、募集詳細へ渡す印。 */
export interface EventDetailLocationState {
  justCreated?: boolean;
  /** 募集は作成したが、写真の保存を断られた理由 */
  photoRejection?: PhotoRejection;
}

/** 写真の保存を断られたときの案内。MVP には編集がないため、後から写真を足せないことも示す */
const PHOTO_REJECTION_MESSAGES: Record<PhotoRejection, string> = {
  notAllowed: '写真は保存できませんでした。開催の開始の後や中止の後は、写真を追加できません。',
  limit: '写真は保存できませんでした。写真は1件に3枚までです。',
  invalidPhoto: '写真は保存できませんでした。写真の形式か大きさに対応していません。',
};

/**
 * SCR-006 募集詳細（EVT-03・APP-01・APP-08・CND-10）。立場ごとの表示は docs/10の5-3。
 * 通報は、サイクル4で作る（docs/04の9-3）。
 */
export function EventDetailPage() {
  const { eventId = '' } = useParams();
  const { result, retry, reload } = useEvent(eventId);

  switch (result.status) {
    case 'loading':
      return <LoadingMessage />;
    case 'error':
      return <ErrorMessage onRetry={retry} />;
    case 'ready':
      return result.value ? (
        // 別の募集へ移ったときに、前の募集の案内を残さない
        <EventDetail key={result.value.id} event={result.value} onChanged={reload} />
      ) : (
        <NotFoundPage />
      );
  }
}

function LoadingMessage() {
  useDocumentTitle('募集詳細');

  return (
    <div role="status" className="px-4 py-12 text-center text-muted">
      募集を読み込んでいます
    </div>
  );
}

interface ErrorMessageProps {
  onRetry: () => void;
}

function ErrorMessage({ onRetry }: ErrorMessageProps) {
  useDocumentTitle('募集詳細');

  return (
    <StatusMessage title="募集を読み込めませんでした" headingLevel="h1" role="alert">
      <p>通信の状態を確認して、もう一度お試しください。</p>
      <Button onClick={onRetry}>もう一度読み込む</Button>
      <ButtonLink to="/" variant="text">
        募集一覧へ戻る
      </ButtonLink>
    </StatusMessage>
  );
}

interface EventDetailProps {
  event: EventDetailData;
  /** 応募などで、募集の内容が変わったときに呼ぶ */
  onChanged: () => void;
}

function EventDetail({ event, onChanged }: EventDetailProps) {
  useDocumentTitle(event.title);
  // 作成した直後は「募集を公開しました」を通知で示す
  useFlashToast('justCreated', '募集を公開しました。');
  const apply = useApply(event.id, onChanged);
  const showLocation = event.isHost || canSeeLocation(event);
  const photoRejection = (useLocation().state as EventDetailLocationState | null)?.photoRejection;

  return (
    <article className="flex grow flex-col">
      <div className="mx-auto w-full max-w-280 grow px-4 pt-2 pb-8">
        {photoRejection && (
          <p
            role="alert"
            className="mb-3 rounded-xl border border-danger bg-surface px-4 py-3 font-bold text-danger"
          >
            {PHOTO_REJECTION_MESSAGES[photoRejection]}
          </p>
        )}
        {apply.error && (
          <p
            role="alert"
            className="mb-3 rounded-xl border border-danger bg-surface px-4 py-3 font-bold text-danger"
          >
            {apply.error}
          </p>
        )}

        <div className="mt-1 mb-5 flex flex-col items-start gap-2">
          <EventStateBadge state={event.state} />
          <h1 className="text-2xl leading-snug font-bold">{event.title}</h1>
        </div>

        {/* 並び順は docs/11の5-1。スマートフォンは1列、PCは左に内容、右に日時・残り枠・操作 */}
        <div className="grid items-start gap-6 lg:grid-cols-[minmax(0,1fr)_24rem] lg:gap-10">
          <aside
            aria-label="開催の情報と申し込み"
            className="rounded-2xl border border-line bg-surface p-4 lg:col-start-2 lg:row-start-1 lg:p-6"
          >
            <EventFacts event={event} />
            {/* 説明・持ち物・ホームページも上の白い枠に入れ、写真より上に置く（2026-11-30 ユーザーの決定）。
                長い説明で申し込みのボタンが画面の外に出ないよう、PCでも枠を固定しない */}
            <div className="mt-3.5 flex flex-col gap-3.5 border-t border-line pt-3.5">
              {event.description !== null && (
                <TextSection title="説明">{event.description}</TextSection>
              )}
              {event.belongings !== null && (
                <TextSection title="持ち物">{event.belongings}</TextSection>
              )}
              {event.websiteUrl !== null && <WebsiteLink url={event.websiteUrl} />}
              {/* 主催者も同じ枠に入れる（2026-11-30 ユーザーの決定） */}
              <section>
                <h2 className="text-muted">主催者</h2>
                <p className="mb-3 font-bold">{event.hostNickname}</p>
                {/* 応募の前でも、主催者に質問できる（docs/11の3-1） */}
                <StartConversationButton event={event} />
              </section>
            </div>
            <div className="mt-5 hidden lg:block">
              <EventActions event={event} apply={apply} />
            </div>
          </aside>

          <div className="flex flex-col gap-6 lg:col-start-1 lg:row-start-1">
            {showLocation ? (
              <LocationSection eventId={event.id} isHost={event.isHost} />
            ) : (
              <section className="rounded-2xl border border-line bg-surface p-4">
                <h2 className="text-lg font-bold">開催場所住所</h2>
                <p className="text-muted">参加が承認された人だけに表示されます。</p>
              </section>
            )}
            <ReportEventLink event={event} />
            {/* 写真はいちばん下に置く（2026-11-30 ユーザーの決定） */}
            {event.photos.length > 0 && <PhotoSlider photos={event.photos} />}
          </div>
        </div>
      </div>

      {/* 下部の移動の上に固定し、重ねない */}
      <div className="sticky bottom-(--member-nav-h) z-10 border-t border-line bg-surface px-4 py-3 lg:hidden">
        <div className="mx-auto max-w-160">
          <EventActions event={event} apply={apply} />
        </div>
      </div>
    </article>
  );
}

/**
 * サークルのホームページ（2026-11-30 ユーザーの決定）。ドメイン名を示し、外部のページとして開く。
 * 外部のページから、この画面を操作されないよう、また評価を渡さないよう rel を付ける。
 */
function WebsiteLink({ url }: { url: string }) {
  const domain = websiteDomain(url);
  // DB の CHECK で https だけに限るが、形の正しくない値は示さない
  if (!domain) return null;
  return (
    <section>
      <h2 className="text-muted">サークルのホームページ</h2>
      <a
        href={url}
        target="_blank"
        rel="noopener noreferrer nofollow"
        className="inline-flex min-h-11 items-center gap-1 font-bold break-all text-main-strong underline"
      >
        {domain}
        <span className="sr-only">（外部のページを新しいタブで開きます）</span>
        <svg
          aria-hidden="true"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          strokeWidth="2"
          className="size-4 shrink-0"
        >
          <path d="M14 4h6v6M20 4l-9 9M18 14v6H4V6h6" />
        </svg>
      </a>
      <p className="text-muted">
        外部のページです。主催者が載せたもので、内容は運営者が確かめていません。
      </p>
    </section>
  );
}

/**
 * 募集の通報（SAFE-02）への入口。ログイン中の、主催者以外の人だけ（docs/10の6-6）。
 * 操作が通報だけのため、文字のリンクで置く。通報できるかは窓口（本番はDB）が決める。
 */
function ReportEventLink({ event }: { event: EventDetailData }) {
  const viewer = useViewer();
  if (!isMemberViewer(viewer) || event.isHost) return null;
  return (
    <p className="text-right">
      <Link
        to={`/report/event/${event.id}`}
        className="inline-flex min-h-11 items-center text-sub underline"
      >
        この募集を通報する
      </Link>
    </p>
  );
}

function EventFacts({ event }: { event: PublicEvent }) {
  const filledRatio = (event.capacity - event.remaining) / event.capacity;
  // 満員は、受付中と色みを変えて示す（docs/11の5-2「状態の色」）
  const full = event.state === 'full';

  return (
    <dl className="flex flex-col gap-3.5">
      <Fact term="開催日時">{formatDateTimeRange(event.startsAt, event.endsAt)}</Fact>
      <Fact term="開催地">{areaLabel(event.area)}</Fact>
      <Fact term="残り枠">
        <span className={`text-2xl ${full ? 'text-accent-ink' : 'text-main-strong'}`}>
          {full ? '満員' : `${event.remaining}枠`}
        </span>
        <span className="ml-2 font-normal text-sub">募集{event.capacity}人</span>
        <span
          aria-hidden="true"
          className={`mt-1 block h-2.5 overflow-hidden rounded-full ${
            full ? 'bg-accent-tint' : 'bg-main-tint'
          }`}
        >
          <span
            className={`block h-full rounded-full ${full ? 'bg-accent' : 'bg-main'}`}
            style={{ width: `${filledRatio * 100}%` }}
          />
        </span>
      </Fact>
      <Fact term="参加費">{formatFee(event.fee)}</Fact>
      <Fact term="対象レベル">{levelsLabel(event.targetLevels)}</Fact>
      {/* 種別は任意。選ばれていない募集では示さない */}
      {event.kind && <Fact term="種別">{kindLabel(event.kind)}</Fact>}
    </dl>
  );
}

interface FactProps {
  term: string;
  children: ReactNode;
}

function Fact({ term, children }: FactProps) {
  return (
    <div>
      <dt className="text-muted">{term}</dt>
      <dd className="font-bold">{children}</dd>
    </div>
  );
}

interface TextSectionProps {
  title: string;
  children: string;
}

function TextSection({ title, children }: TextSectionProps) {
  return (
    <section>
      <h2 className="text-muted">{title}</h2>
      <p className="whitespace-pre-line">{children}</p>
    </section>
  );
}

/** 応募できない状態の理由。満員では応募できる（docs/11の2-2） */
const CLOSED_REASONS: Record<Exclude<EventState, 'open' | 'full'>, string> = {
  closed: '受付は終了しました。',
  ongoing: '開催中のため、応募できません。',
  ended: 'この募集は終了しました。',
  cancelled: 'この募集は中止されました。',
};

/** 承認済みの参加者が住所を見られるか（docs/06の5-4）。最終的な判定は取得の窓口が行う。 */
function canSeeLocation(event: EventDetailData) {
  return (
    event.myApplication?.status === 'approved' &&
    event.state !== 'ended' &&
    event.state !== 'cancelled'
  );
}

interface EventActionsProps {
  event: EventDetailData;
  apply: ApplyControl;
}

/** 立場ごとの操作（docs/10の5-3）。1つだけを目立たせる。 */
function EventActions({ event, apply }: EventActionsProps) {
  if (event.isHost) {
    // 編集（一般公開の前、M-02）と締切・再開（公開後、M-03）は、MVPでは置かない
    return (
      <div className="flex flex-col items-center gap-2">
        {event.hostSummary && (
          <p className="text-center text-sub">
            承認待ち <span className="font-bold text-ink">{event.hostSummary.pendingCount}</span>
            人・承認済み{' '}
            <span className="font-bold text-ink">{event.hostSummary.approvedCount}</span>人
          </p>
        )}
        {/* 「応募者を見る」は中央にそろえる（2026-11-27 ユーザーの決定） */}
        <div className="flex w-full max-w-80 flex-col">
          <ButtonLink to={`/events/${event.id}/applicants`}>応募者を見る</ButtonLink>
        </div>
        {/* 中止の確認は、影響の説明を読みやすいよう幅いっぱいに出す */}
        <div className="w-full">
          <CancelEventAction event={event} onChanged={apply.onChanged} />
        </div>
      </div>
    );
  }
  if (event.myApplication) {
    return <MyApplicationStatus event={event} apply={apply} />;
  }
  if (event.state !== 'open' && event.state !== 'full') {
    return <p className="text-center font-bold text-sub">{CLOSED_REASONS[event.state]}</p>;
  }
  return (
    <div className="flex flex-col gap-2">
      {/* 満員でも応募でき、承認するかは主催者が判断する（docs/11の2-2） */}
      {event.state === 'full' && (
        <p className="text-center font-bold text-accent-ink">
          満員です。応募すると主催者が判断します。
        </p>
      )}
      <ApplyActions event={event} apply={apply} />
    </div>
  );
}

interface ApplyActionsProps extends EventActionsProps {
  /** 再応募では「もう一度応募する」 */
  label?: string;
}

function ApplyActions({ event, apply, label = '応募する' }: ApplyActionsProps) {
  const viewer = useViewer();
  if (!viewer) return <GuestActions eventId={event.id} />;
  // 管理者・利用停止中の人は応募できない（docs/11の4-1・4-2）。断るのは窓口（本番はDB）
  if (!isMemberViewer(viewer))
    return <p className="text-center text-sub">{restrictedReason(viewer)}</p>;
  if (!viewer.profile) {
    return (
      <div className="flex flex-col gap-2">
        <p className="text-center text-sub">応募するには、プロフィールの登録が必要です。</p>
        {/* 登録した後は、この画面に戻る（docs/11の追加-10） */}
        <ButtonLink
          to={`/profile/edit?${new URLSearchParams({ next: `/events/${event.id}` }).toString()}`}
        >
          プロフィールを登録する
        </ButtonLink>
      </div>
    );
  }
  return (
    <Button
      disabled={apply.submitting}
      onClick={() => {
        void apply.submit();
      }}
    >
      {apply.submitting ? '応募しています' : label}
    </Button>
  );
}

/**
 * 自分の応募の状態（docs/11の2-3）と、状態ごとの操作（docs/10の11-3）。
 * 開始後に残った承認待ちは「受付終了」と示す（docs/10の5-3）。
 */
function MyApplicationStatus({ event, apply }: EventActionsProps) {
  const mine = event.myApplication;
  if (!mine) return null;
  const started = event.state === 'ongoing' || event.state === 'ended';
  // 応募を受け付けない理由。受け付ける（受付中・満員）なら null
  const closedReason =
    event.state === 'open' || event.state === 'full' ? null : CLOSED_REASONS[event.state];
  const accepting = closedReason === null;
  const text = (() => {
    switch (mine.status) {
      case 'approved':
        return canSeeLocation(event)
          ? '参加が承認されました。開催場所住所を表示しています。'
          : '参加が承認されていました。';
      case 'pending':
        return started || event.state === 'cancelled'
          ? '承認されないまま、受付が終わりました。'
          : '応募しました。主催者の承認を待っています。';
      case 'rejected':
        return 'この募集への応募は却下されました。';
      case 'revoked':
        return '主催者が参加の承認を取り消しました。この募集には、もう応募できません。';
      case 'cancelled':
        return '参加をキャンセルしました。';
      case 'retracted':
        return '応募を取り下げました。';
    }
  })();
  const canReapplyNow = mine.canReapply && accepting;
  // キャンセル・取り下げの後で、応募が合計3回に達した場合
  const reachedLimit =
    (mine.status === 'cancelled' || mine.status === 'retracted') && !mine.canReapply && accepting;

  return (
    <div className="flex flex-col gap-2">
      <div className="flex flex-col items-center gap-1 text-center">
        <p>
          <span className="sr-only">あなたの応募：</span>
          <ApplicationStatusBadge status={mine.status} eventState={event.state} />
        </p>
        <p className="font-bold text-sub">{text}</p>
        {reachedLimit && (
          <p className="text-sub">
            同じ募集への応募は合計{MAX_ATTEMPTS}回までのため、もう応募できません。
          </p>
        )}
        {/* 中止は応募の状態によらず示す。キャンセル・取り下げの後は、再応募できない理由として示す */}
        {closedReason &&
          (event.state === 'cancelled' ||
            mine.status === 'cancelled' ||
            mine.status === 'retracted') && <p className="text-sub">{closedReason}</p>}
      </div>
      {canReapplyNow && (
        <>
          {event.state === 'full' && (
            <p className="text-center font-bold text-accent-ink">
              満員です。応募すると主催者が判断します。
            </p>
          )}
          <ApplyActions event={event} apply={apply} label="もう一度応募する" />
          <p className="text-center text-sub">同じ募集への応募は合計{MAX_ATTEMPTS}回までです。</p>
        </>
      )}
      {canChangeOwnApplication(event.state) && (
        <OwnApplicationActions
          applicationId={mine.id}
          status={mine.status}
          eventState={event.state}
          onChanged={apply.onChanged}
        />
      )}
    </div>
  );
}

interface ApplyControl {
  submitting: boolean;
  /** 応募・キャンセルなどの後に、募集を読み込み直す */
  onChanged: () => void;
  /** 応募できなかった理由。応募できた場合は通知で示し、状態（承認待ち）は画面に残る */
  error: string | null;
  submit: () => Promise<void>;
}

const APPLY_ERRORS: Record<ApplyRejection, string> = {
  notLoggedIn: 'ログインしてから応募してください。',
  profileRequired: '応募するには、プロフィールの登録が必要です。',
  ownEvent: '自分の募集には応募できません。',
  alreadyApplied: 'この募集には、すでに応募しています。',
  notReapplicable: 'この募集には、もう応募できません。',
  attemptLimit: `同じ募集への応募は、合計${MAX_ATTEMPTS}回までです。`,
  notAccepting: '受付が終わったため、応募できませんでした。',
  rateLimited: '応募の回数の上限（1日20件）に達しました。時間をおいてお試しください。',
  // ブロックで断った場合。理由は示さない（docs/11の3-1）
  notAllowed: '応募できません',
  notFound: 'この募集は見つかりませんでした。',
};

/** 応募。結果は同じ画面に示す（docs/11の追加-09）。 */
function useApply(eventId: string, onChanged: () => void): ApplyControl {
  const repository = useApplicationRepository();
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const toast = useToast();

  const submit = async () => {
    if (submitting) return;
    setSubmitting(true);
    setError(null);
    try {
      const result = await repository.applyToEvent(eventId);
      if (result.status === 'applied') toast('応募しました。');
      else setError(APPLY_ERRORS[result.reason]);
      // 応募の状態や残り枠が変わるため、読み込み直す
      onChanged();
    } catch {
      setError('応募できませんでした。通信の状態を確認して、もう一度お試しください。');
    } finally {
      setSubmitting(false);
    }
  };

  return { submitting, error, submit, onChanged };
}

interface GuestActionsProps {
  eventId: string;
}

/** 未ログインの操作。ログインと新規登録への移動だけを置く（docs/10の5-3）。 */
function GuestActions({ eventId }: GuestActionsProps) {
  return (
    <div className="flex flex-col gap-2">
      {/* ログインした後は、この画面に戻る（docs/11の追加-10） */}
      <ButtonLink to={loginPath(`/events/${eventId}`)}>ログインして応募する</ButtonLink>
      <ButtonLink to="/signup" variant="secondary">
        新規登録
      </ButtonLink>
    </div>
  );
}

interface LocationSectionProps {
  eventId: string;
  isHost: boolean;
}

/** 主催者と承認済みの参加者に見せる住所・施設名・集合場所。取得の窓口が許可した場合だけ表示する。 */
function LocationSection({ eventId, isHost }: LocationSectionProps) {
  const { result, retry } = useEventLocation(eventId, true);

  return (
    <section
      aria-labelledby="event-location-heading"
      className="rounded-2xl border border-accent bg-accent-tint p-4"
    >
      <div className="mb-2 flex flex-wrap items-center gap-2">
        <h2 id="event-location-heading" className="text-lg font-bold">
          開催場所住所
        </h2>
        <Badge tone="accent">承認された人だけ</Badge>
      </div>
      {result.status === 'loading' && (
        <p role="status" className="text-muted">
          住所を読み込んでいます
        </p>
      )}
      {result.status === 'error' && (
        <div role="alert" className="flex flex-col items-start gap-2">
          <p>住所を読み込めませんでした。</p>
          <Button variant="secondary" size="small" onClick={retry}>
            もう一度読み込む
          </Button>
        </div>
      )}
      {result.status === 'ready' &&
        (result.location ? (
          <>
            <p className="mb-3 text-accent-ink">
              {isHost
                ? '主催者のあなたと、参加が承認された人だけに表示されます。'
                : '主催者と、参加が承認された人だけに表示されます。'}
            </p>
            <dl className="flex flex-col gap-3">
              {result.location.venueName !== null && (
                <Fact term="施設名">{result.location.venueName}</Fact>
              )}
              <Fact term="住所">{result.location.address}</Fact>
              {result.location.note !== null && (
                <Fact term="集合場所など">
                  <span className="whitespace-pre-line">{result.location.note}</span>
                </Fact>
              )}
            </dl>
          </>
        ) : (
          <p className="text-muted">住所を表示できません。</p>
        ))}
    </section>
  );
}
