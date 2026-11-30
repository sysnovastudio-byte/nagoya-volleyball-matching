import { useState } from 'react';
import { useToast } from '../../app/toastContext';
import { Button } from '../../components/ui/Button';
import { canHideParticipation } from './participationFilter';
import { useApplicationRepository } from './repositoryContext';
import type { HideParticipationRejection, MyParticipation } from './types';

const ERRORS: Record<HideParticipationRejection, string> = {
  notFound: '応募が見つかりませんでした。',
  notHideable: '応募の状態が変わったため、削除できませんでした。',
};

interface HideParticipationActionProps {
  item: MyParticipation;
  /** 削除の後に、一覧を読み込み直す */
  onChanged: () => void;
}

/**
 * 「応募一覧」から自分の応募を削除する（2026-11-30 ユーザーの決定）。本人の一覧から隠すだけで、
 * 主催者の記録は残る。承認待ち・承認済みは、募集が終わるまで出さない。戻せないため確認を挟む。
 */
export function HideParticipationAction({ item, onChanged }: HideParticipationActionProps) {
  const repository = useApplicationRepository();
  const toast = useToast();
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!canHideParticipation(item)) return null;

  const submit = async () => {
    if (busy) return;
    setBusy(true);
    setError(null);
    try {
      const result = await repository.hideParticipation(item.applicationId);
      if (result.status === 'done') {
        toast('応募一覧から削除しました。');
        onChanged();
        return;
      }
      setError(ERRORS[result.reason]);
      onChanged();
    } catch {
      setError('削除できませんでした。通信の状態を確認して、もう一度お試しください。');
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="flex flex-col items-stretch gap-2">
      {error && (
        <p role="alert" className="font-bold text-danger">
          {error}
        </p>
      )}
      {confirming ? (
        <div
          role="group"
          aria-label="応募一覧からの削除の確認"
          className="rounded-xl border border-line bg-surface p-3 text-left"
        >
          <p className="mb-3 font-bold">
            あなたの応募一覧から削除します。元に戻せません。主催者の記録は変わりません。削除しますか？
          </p>
          <div className="flex flex-wrap gap-2">
            <Button
              variant="danger"
              size="small"
              disabled={busy}
              onClick={() => {
                void submit();
              }}
            >
              {busy ? '削除しています' : '一覧から削除する'}
            </Button>
            <Button
              variant="secondary"
              size="small"
              disabled={busy}
              onClick={() => {
                setConfirming(false);
              }}
            >
              やめる
            </Button>
          </div>
        </div>
      ) : (
        <Button
          variant="text"
          size="small"
          onClick={() => {
            setConfirming(true);
            setError(null);
          }}
        >
          一覧から削除する
        </Button>
      )}
    </div>
  );
}
