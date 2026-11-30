import { Button } from '../components/ui/Button';
import { StatusMessage } from '../components/ui/StatusMessage';
import { useDocumentTitle } from './useDocumentTitle';

/**
 * 開くときに読み込む画面（docs/13の4-3）を読み込めなかった場合の表示（2026-11-30 ユーザーの決定）。
 * 新しい版を公開した後に、古い画面を開いたままの人が、分けた画面を読み込めない場合など。
 */
export function LazyLoadError() {
  useDocumentTitle('読み込めませんでした');

  return (
    <StatusMessage title="読み込めませんでした" headingLevel="h1">
      <p>ページを再読み込みしてください。</p>
      <Button
        onClick={() => {
          window.location.reload();
        }}
      >
        再読み込みする
      </Button>
    </StatusMessage>
  );
}
