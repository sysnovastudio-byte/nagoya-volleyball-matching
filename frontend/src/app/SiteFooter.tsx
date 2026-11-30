import { Link } from 'react-router';
import { COPYRIGHT_YEAR, SERVICE_NAME } from '../lib/serviceName';

/**
 * 画面の一番下の、規約等へのリンクと著作権の表示（2026-11-30 ユーザーの決定）。
 * 下部の移動があるスマートフォンでは出さず、同じ内容を設定（SCR-015）に置く。PCは常に出す。
 */
export function SiteFooter({ hideOnPhone }: { hideOnPhone: boolean }) {
  return (
    <footer
      className={`border-t border-line bg-surface px-4 py-4 text-sub ${hideOnPhone ? 'hidden lg:block' : ''}`}
    >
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
