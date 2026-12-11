import { useCallback, useEffect, useRef, useState, type ReactNode } from 'react';
import { BotCheckSlot } from './AuthLayout';

/** Cloudflare Turnstile の、画面で使う部分（https://developers.cloudflare.com/turnstile/）。 */
interface Turnstile {
  render(
    element: HTMLElement,
    options: {
      sitekey: string;
      language: string;
      callback: (token: string) => void;
      'expired-callback': () => void;
      'error-callback': () => void;
    },
  ): string | undefined;
  remove(widgetId: string): void;
}

declare global {
  interface Window {
    turnstile?: Turnstile;
  }
}

const SCRIPT_URL = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';

/** Supabase Auth の CAPTCHA 保護に送るトークンのサイトキー。ない場合は Bot対策の置き場所だけを示す。 */
const SITE_KEY = import.meta.env.VITE_TURNSTILE_SITE_KEY;

export const BOT_CHECK_FAILED_MESSAGE =
  'Bot対策の確認ができませんでした。確認が終わってから、もう一度お試しください。';
export const BOT_CHECK_PENDING_MESSAGE = 'Bot対策の確認が終わるまでお待ちください。';

let scriptLoading: Promise<void> | null = null;

function loadScript(): Promise<void> {
  if (window.turnstile) return Promise.resolve();
  scriptLoading ??= new Promise<void>((resolve, reject) => {
    const script = document.createElement('script');
    script.src = SCRIPT_URL;
    script.async = true;
    script.onload = () => {
      resolve();
    };
    script.onerror = () => {
      scriptLoading = null; // 次に開いたときに読み込み直す
      script.remove();
      reject(new Error('Turnstile を読み込めませんでした。'));
    };
    document.head.append(script);
  });
  return scriptLoading;
}

/** Turnstile のウィジェット。確認が終わるとトークンを渡し、期限切れ・失敗では null を渡す。 */
export function TurnstileWidget({
  siteKey,
  onToken,
}: {
  siteKey: string;
  onToken: (token: string | null) => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const [loadFailed, setLoadFailed] = useState(false);

  useEffect(() => {
    let widgetId: string | undefined;
    let active = true;
    loadScript().then(
      () => {
        if (!active || !ref.current || !window.turnstile) return;
        widgetId = window.turnstile.render(ref.current, {
          sitekey: siteKey,
          language: 'ja',
          callback: (token) => {
            onToken(token);
          },
          'expired-callback': () => {
            onToken(null);
          },
          // 失敗の表示と、やり直しはウィジェットが行う
          'error-callback': () => {
            onToken(null);
          },
        });
      },
      () => {
        if (active) setLoadFailed(true);
      },
    );
    return () => {
      active = false;
      if (widgetId) window.turnstile?.remove(widgetId);
    };
  }, [siteKey, onToken]);

  return (
    <div role="group" aria-label="Bot対策の確認" className="min-h-16">
      {loadFailed ? (
        <p className="text-danger">
          Bot対策の確認を読み込めませんでした。通信の状態を確認して、画面を読み込み直してください。
        </p>
      ) : (
        <div ref={ref} />
      )}
    </div>
  );
}

/**
 * 認証の送信（ログイン・登録・再設定・再送）に付ける Bot対策（SAFE-10、docs/11 の Q-48）。
 * トークンは1回だけ使えるため、送信のたびに reset で確認をやり直す。
 * サイトキーがない場合（ダミー・画面の試験）は確認を求めず、置き場所だけを示す。
 */
export function useBotCheck(siteKey: string | undefined = SITE_KEY): {
  slot: ReactNode;
  /** 送ってよいか（確認が終わったか、確認を求めないか） */
  ready: boolean;
  /** Supabase Auth に渡すトークン。確認を求めない場合は undefined */
  token: string | undefined;
  reset: () => void;
} {
  const [token, setToken] = useState<string | null>(null);
  const [round, setRound] = useState(0);
  const reset = useCallback(() => {
    setToken(null);
    setRound((value) => value + 1);
  }, []);

  if (!siteKey) return { slot: <BotCheckSlot />, ready: true, token: undefined, reset };
  return {
    slot: <TurnstileWidget key={round} siteKey={siteKey} onToken={setToken} />,
    ready: token !== null,
    token: token ?? undefined,
    reset,
  };
}
