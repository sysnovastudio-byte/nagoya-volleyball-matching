import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it } from 'vitest';
import { DESCRIPTION_TEMPLATE } from '../features/events/descriptionTemplate';
import { SERVICE_NAME } from '../lib/serviceName';
import { renderApp } from '../test/renderApp';

describe('サービス名とフッター（2026-11-30 ユーザーの決定）', () => {
  it('上部の帯とページの題名にサービス名を示す', async () => {
    renderApp('/');
    expect(await screen.findByRole('link', { name: SERVICE_NAME })).toHaveAttribute('href', '/');
    await waitFor(() => {
      expect(document.title).toBe(`募集一覧｜${SERVICE_NAME}`);
    });
  });

  it('フッターに規約等へのリンクと著作権の表示を置く', async () => {
    renderApp('/');
    const footer = await screen.findByRole('contentinfo');
    expect(within(footer).getByRole('link', { name: '利用規約' })).toHaveAttribute(
      'href',
      '/terms',
    );
    expect(within(footer).getByRole('link', { name: 'プライバシーポリシー' })).toHaveAttribute(
      'href',
      '/privacy',
    );
    expect(within(footer).getByText('© 2026 バレいこ')).toBeInTheDocument();
  });
});

describe('ホームの「募集を作る」', () => {
  it('募集したことがない人には、小さなリンクで出す', async () => {
    renderApp('/', { userId: 'dev-user-a' });
    expect(await screen.findByRole('link', { name: '募集を作る' })).toHaveAttribute(
      'href',
      '/events/new',
    );
    expect(screen.getAllByRole('link', { name: '募集を作る' })).toHaveLength(1);
  });

  it('募集したことがある人には、大きなボタンで出す', async () => {
    renderApp('/', { userId: 'dev-user-b' });
    // スマートフォンの固定の帯と、PCの見出しの横の2か所に置く（表示は画面の幅で切り替える）
    await waitFor(() => {
      expect(screen.getAllByRole('link', { name: '募集を作る' })).toHaveLength(2);
    });
  });

  it('未ログインには出さない', async () => {
    renderApp('/');
    await screen.findByRole('heading', { name: '募集一覧' });
    expect(screen.queryByRole('link', { name: '募集を作る' })).not.toBeInTheDocument();
  });
});

describe('絞り込みの「条件」', () => {
  it('条件を選んでいるときは、塗りの色で示す', async () => {
    renderApp('/?status=open');
    const button = await screen.findByRole('button', { name: '条件（1）' });
    expect(button.className).toContain('bg-main');
    expect(button.className).not.toContain('bg-surface');
  });
});

describe('募集作成の説明のテンプレート', () => {
  it('ボタンで説明欄にテンプレートを入れ、その後も編集できる', async () => {
    const user = userEvent.setup();
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    const description = screen.getByLabelText(/^説明/);

    await user.click(screen.getByRole('button', { name: 'テンプレートを入れる' }));
    expect(description).toHaveValue(DESCRIPTION_TEMPLATE);

    await user.type(description, '追記');
    expect(description).toHaveValue(`${DESCRIPTION_TEMPLATE}追記`);
  });

  it('書いてある説明は消さず、末尾に加える', async () => {
    const user = userEvent.setup();
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    const description = screen.getByLabelText(/^説明/);
    await user.type(description, 'はじめに');

    await user.click(screen.getByRole('button', { name: 'テンプレートを入れる' }));
    expect(description).toHaveValue(`はじめに\n\n${DESCRIPTION_TEMPLATE}`);
  });
});
