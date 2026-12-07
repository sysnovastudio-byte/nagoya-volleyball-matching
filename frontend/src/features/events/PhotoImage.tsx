import { useState, type ComponentProps } from 'react';
import { useEventRepository } from './repositoryContext';

type PhotoImageProps = Omit<ComponentProps<'img'>, 'src' | 'onError'> & { src: string };

/**
 * 募集の写真。期限付きURLの期限が切れるなどで読み込めなかったら、URLを1回だけ取り直して表示し直す
 * （2026-12-07 ユーザーの決定）。取り直しても読み込めなければ、そのままにする。
 */
export function PhotoImage({ src, alt, ...props }: PhotoImageProps) {
  const repository = useEventRepository();
  const [state, setState] = useState({ base: src, url: src, retried: false });
  // 別の写真に変わったら、取り直しの状態を戻す
  const current = state.base === src ? state : { base: src, url: src, retried: false };

  return (
    <img
      {...props}
      src={current.url}
      alt={alt}
      onError={() => {
        if (current.retried) return;
        setState({ ...current, retried: true });
        repository.refreshPhotoUrl(src).then(
          (url) => {
            if (url) setState({ base: src, url, retried: true });
          },
          () => undefined,
        );
      }}
    />
  );
}
