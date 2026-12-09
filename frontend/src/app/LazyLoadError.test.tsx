import { screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { renderApp } from '../test/renderApp';

// 開くときに読み込む画面を、読み込めなかった場合にする
vi.mock('../features/legal/LegalPages', () => {
  throw new Error('読み込みの失敗');
});

describe('開くときに読み込む画面', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('読み込めなければ、再読み込みを促し、ボタンで再読み込みする', async () => {
    const user = userEvent.setup({ delay: null });
    const reload = vi.fn();
    vi.stubGlobal('location', { ...window.location, reload });

    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    vi.spyOn(console, 'warn').mockImplementation(() => undefined);
    renderApp('/terms');

    expect(
      await screen.findByRole('heading', { level: 1, name: '読み込めませんでした' }),
    ).toBeInTheDocument();
    expect(screen.getByText('ページを再読み込みしてください。')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: '再読み込みする' }));
    expect(reload).toHaveBeenCalledTimes(1);
  });
});
