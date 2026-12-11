import { act, render, renderHook, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useBotCheck } from './botCheck';

type RenderOptions = { callback: (token: string) => void; 'expired-callback': () => void };

/** Turnstile の偽物。読み込み済みにして、確認の結果を試験から渡せるようにする。 */
function fakeTurnstile() {
  const widgets: RenderOptions[] = [];
  const turnstile = {
    render: vi.fn((_element: HTMLElement, options: RenderOptions) => {
      widgets.push(options);
      return `w${widgets.length}`;
    }),
    remove: vi.fn(),
  };
  window.turnstile = turnstile;
  return { turnstile, widgets };
}

afterEach(() => {
  delete window.turnstile;
});

describe('useBotCheck', () => {
  it('サイトキーがない場合は確認を求めず、置き場所だけを示す', () => {
    const { result } = renderHook(() => useBotCheck(undefined));
    expect(result.current.ready).toBe(true);
    expect(result.current.token).toBeUndefined();
    render(<>{result.current.slot}</>);
    expect(screen.getByRole('group', { name: 'Bot対策の確認' })).toHaveTextContent('未接続');
  });

  it('確認が終わるまで送れず、終わるとトークンを渡す。期限切れ・やり直しで再び待つ', async () => {
    const { turnstile, widgets } = fakeTurnstile();
    let bot: ReturnType<typeof useBotCheck> | undefined;
    function Form() {
      bot = useBotCheck('site-key');
      return <>{bot.slot}</>;
    }
    render(<Form />);
    await vi.waitFor(() => {
      expect(turnstile.render).toHaveBeenCalled();
    });
    expect(turnstile.render.mock.calls[0]?.[1]).toMatchObject({
      sitekey: 'site-key',
      language: 'ja',
    });
    expect(bot?.ready).toBe(false);

    act(() => {
      widgets[0]?.callback('token-1');
    });
    expect(bot).toMatchObject({ ready: true, token: 'token-1' });

    act(() => {
      widgets[0]?.['expired-callback']();
    });
    expect(bot?.ready).toBe(false);

    // トークンは1回だけ使えるため、送った後はウィジェットを作り直す
    act(() => {
      widgets[0]?.callback('token-2');
    });
    act(() => {
      bot?.reset();
    });
    expect(bot?.ready).toBe(false);
    await vi.waitFor(() => {
      expect(turnstile.render).toHaveBeenCalledTimes(2);
    });
    expect(turnstile.remove).toHaveBeenCalledWith('w1');
  });
});
