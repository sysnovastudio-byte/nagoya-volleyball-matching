import { Link, useLocation } from 'react-router';
import { ButtonLink } from '../components/ui/Button';
import { loginPath } from '../features/auth/loginRedirect';
import { useViewer } from '../features/auth/sessionContext';
import { SERVICE_NAME } from '../lib/serviceName';
import { MemberNav } from './MemberNav';

/** restricted：管理者・利用停止中の人。一般の利用者の移動を出さず、設定だけに移れる */
type HeaderMode = 'loading' | 'guest' | 'member' | 'restricted';

interface PublicHeaderProps {
  mode: HeaderMode;
}

/**
 * 上部の帯（docs/11の5-1）。サービス名は Q-38（2026-11-30 ユーザーの決定）。
 * 未ログインはログイン・新規登録、ログイン後はPCだけ主な移動を置く。
 * ログイン中は、スマートフォンでもニックネームを示す（だれでログインしているか分かるようにする）。
 */
export function PublicHeader({ mode }: PublicHeaderProps) {
  const { pathname, search } = useLocation();
  // ログイン・新規登録・メール認証の画面から、さらに戻り先を重ねない
  const isAuthPage =
    pathname === '/login' || pathname.startsWith('/signup') || pathname.startsWith('/auth/');
  const here = isAuthPage ? '/' : `${pathname}${search}`;

  return (
    <header className="border-b border-line bg-surface">
      <div className="mx-auto flex min-h-15 max-w-288 items-center gap-2 px-4 py-2">
        <Link
          to="/"
          className="flex min-h-11 grow items-center gap-2 font-bold text-main-strong hover:underline"
        >
          {/* ロゴ（背景を透明にしたもの）。名前の読み上げは画像の代替テキストで1回だけにする */}
          <img src="/logo.png" alt={SERVICE_NAME} width={33} height={32} className="h-8 w-auto" />
          <span aria-hidden="true">{SERVICE_NAME}</span>
        </Link>
        {mode === 'guest' && (
          <nav aria-label="アカウント" className="flex shrink-0 items-center gap-1">
            <ButtonLink to={loginPath(here)} variant="text" size="small">
              ログイン
            </ButtonLink>
            <ButtonLink to="/signup" size="small">
              新規登録
            </ButtonLink>
          </nav>
        )}
        {mode === 'restricted' && <RestrictedAccount />}
        {/* PCでは上部の移動にニックネームを示すため、スマートフォンだけに出す */}
        {mode === 'member' && <ViewerName />}
        {mode === 'member' && (
          <div className="hidden shrink-0 lg:block">
            <MemberNav placement="top" />
          </div>
        )}
      </div>
    </header>
  );
}

/** 管理者・利用停止中の人の、アカウントの種類と設定への移動（ログアウト・管理の画面の入口）。 */
function RestrictedAccount() {
  const viewer = useViewer();
  if (!viewer) return null;
  return (
    <nav aria-label="アカウント" className="flex shrink-0 items-center gap-2">
      <span className="text-sub">
        {viewer.role === 'admin' ? '管理用のアカウント' : '利用停止中'}
      </span>
      <ButtonLink to="/settings" variant="text" size="small">
        設定
      </ButtonLink>
    </nav>
  );
}

/** ログイン中の人のニックネーム。押すと自分のプロフィールへ移る。未登録なら登録へ。 */
function ViewerName() {
  const viewer = useViewer();
  if (!viewer) return null;
  const nickname = viewer.profile?.nickname;
  return (
    <Link
      to={nickname ? '/profile' : '/profile/edit'}
      className="flex min-h-11 max-w-[45%] min-w-0 shrink items-center gap-1.5 rounded-full px-2 font-bold text-ink hover:underline lg:hidden"
    >
      <svg
        aria-hidden="true"
        viewBox="0 0 24 24"
        fill="currentColor"
        className="size-5 shrink-0 text-main"
      >
        <circle cx="12" cy="8" r="4.5" />
        <path d="M3 22c0-5 4-8.5 9-8.5s9 3.5 9 8.5z" />
      </svg>
      <span className="sr-only">ログイン中：</span>
      <span className="truncate">{nickname ?? 'プロフィール未登録'}</span>
    </Link>
  );
}
