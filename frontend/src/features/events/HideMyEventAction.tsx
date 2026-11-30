import { useState } from 'react';
import { useToast } from '../../app/toastContext';
import { Button } from '../../components/ui/Button';
import { useEventRepository } from '../events/repositoryContext';
import type { HideMyEventRejection } from '../events/types';

const ERRORS: Record<HideMyEventRejection, string> = {
  notFound: '募集が見つかりませんでした。',
  notHideable: '開催前の募集は、削除できません。',
};

interface HideMyEventActionProps {
  eventId: string;
  /** 削除の後に、一覧を読み込み直す */
  onChanged: () => void;
}

/**
 * 終わった募集（終了・中止）と非表示になった募集を、主催者の「募集一覧」から削除する（2026-11-30 ユーザーの決定）。
 * 主催者の一覧から隠すだけで、応募した人の記録は変わらない。戻せないため確認を挟む。
 */
export function HideMyEventAction({ eventId, onChanged }: HideMyEventActionProps) {
  const repository = useEventRepository();
  const toast = useToast();
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const submit = async () => {
    if (busy) return;
    setBusy(true);
    setError(null);
    try {
      const result = await repository.hideMyEvent(eventId);
      if (result.status === 'done') {
        toast('募集一覧から削除しました。');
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
          aria-label="募集一覧からの削除の確認"
          className="rounded-xl border border-line bg-surface p-3 text-left"
        >
          <p className="mb-3 font-bold">
            あなたの募集一覧から削除します。元に戻せません。応募した人の記録は変わりません。削除しますか？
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
