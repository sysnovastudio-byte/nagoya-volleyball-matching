import { Link } from 'react-router';

interface PaginationProps {
  page: number;
  pageCount: number;
  /** ページのアドレス。条件はアドレスに持つため、条件を残したまま移る */
  hrefFor: (page: number) => string;
  /** 一覧の下に置くもの。読み上げで、上のものと区別する */
  bottom?: boolean;
}

/** 表示するページ番号。今のページの前後と、最初・最後だけを示し、間は「…」にする。 */
export function pageNumbers(page: number, pageCount: number): (number | 'gap')[] {
  const shown = new Set([1, pageCount, page - 1, page, page + 1]);
  const numbers = [...shown]
    .filter((value) => value >= 1 && value <= pageCount)
    .sort((a, b) => a - b);
  return numbers.flatMap((value, index) => {
    const previous = numbers[index - 1];
    return previous !== undefined && value - previous > 1 ? ['gap' as const, value] : [value];
  });
}

const ITEM_CLASS =
  'inline-flex min-h-11 min-w-11 items-center justify-center rounded-xl px-3 font-bold';

/** 募集一覧のページの選択（2026-11-30 ユーザーの決定）。絞り込みの条件の下に置く。 */
export function Pagination({ page, pageCount, hrefFor, bottom = false }: PaginationProps) {
  if (pageCount <= 1) return null;
  return (
    <nav aria-label={bottom ? 'ページ（一覧の下）' : 'ページ'} className={bottom ? 'mt-6' : 'mb-4'}>
      <ul className="flex flex-wrap items-center gap-1">
        {page > 1 && (
          <li>
            <Link to={hrefFor(page - 1)} className={`${ITEM_CLASS} text-main-strong underline`}>
              前へ
            </Link>
          </li>
        )}
        {pageNumbers(page, pageCount).map((value, index) =>
          value === 'gap' ? (
            <li key={`gap-${String(index)}`} aria-hidden="true" className="px-1 text-muted">
              …
            </li>
          ) : (
            <li key={value}>
              {value === page ? (
                <span aria-current="page" className={`${ITEM_CLASS} bg-main text-white`}>
                  <span className="sr-only">ページ</span>
                  {value}
                </span>
              ) : (
                <Link
                  to={hrefFor(value)}
                  className={`${ITEM_CLASS} border border-line bg-surface text-main-strong`}
                >
                  <span className="sr-only">ページ</span>
                  {value}
                </Link>
              )}
            </li>
          ),
        )}
        {page < pageCount && (
          <li>
            <Link to={hrefFor(page + 1)} className={`${ITEM_CLASS} text-main-strong underline`}>
              次へ
            </Link>
          </li>
        )}
      </ul>
    </nav>
  );
}
