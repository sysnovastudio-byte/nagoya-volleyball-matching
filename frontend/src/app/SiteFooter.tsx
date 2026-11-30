import { Link } from 'react-router';
import { COPYRIGHT_YEAR, SERVICE_NAME } from '../lib/serviceName';

/**
 * 全画面の下の、規約等へのリンクと著作権の表示（2026-11-30 ユーザーの決定）。
 * スマートフォンでは下部の移動に重ならないよう、その高さだけ下を空ける。
 */
export function SiteFooter() {
  return (
    <footer className="border-t border-line bg-surface px-4 pt-4 pb-[calc(1rem+var(--member-nav-h))] text-sub">
      <div className="mx-auto flex max-w-288 flex-wrap items-center justify-between gap-x-6 gap-y-1">
        <ul className="flex flex-wrap gap-x-4">
          <li>
            <Link to="/terms" className="inline-flex min-h-11 items-center underline">
              利用規約
            </Link>
          </li>
          <li>
            <Link to="/privacy" className="inline-flex min-h-11 items-center underline">
              プライバシーポリシー
            </Link>
          </li>
        </ul>
        <p>
          <small className="text-base">
            © {COPYRIGHT_YEAR} {SERVICE_NAME}
          </small>
        </p>
      </div>
    </footer>
  );
}
