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

  it('上部の帯には横長のロゴの画像だけを置く。読み上げは「バレいこ」の1回だけ', async () => {
    renderApp('/');
    const link = await screen.findByRole('link', { name: SERVICE_NAME });
    const logo = within(link).getByRole('img', { name: SERVICE_NAME });
    expect(logo).toHaveAttribute('src', '/logo.png');
    // 文字のサービス名は出さない（ロゴの画像に含まれる）
    expect(link.children).toHaveLength(1);
    expect(link).toHaveTextContent(/^$/);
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

  it('下部の移動があるスマートフォンではフッターを出さず、PCでは出す', async () => {
    renderApp('/', { userId: 'dev-user-a' });
    const footer = await screen.findByRole('contentinfo', { hidden: true });
    // lg より狭い幅では隠し、lg 以上で出す
    expect(footer.className).toContain('hidden');
    expect(footer.className).toContain('lg:block');
  });

  it('下部の移動がない未ログインでは、スマートフォンでもフッターを出す', async () => {
    renderApp('/');
    const footer = await screen.findByRole('contentinfo');
    expect(footer.className).not.toMatch(/(^|\s)hidden(\s|$)/);
  });

  it('設定に、規約等へのリンクと著作権の表示を置く', async () => {
    renderApp('/settings', { userId: 'dev-user-a' });
    const section = (await screen.findByRole('heading', { name: '規約等' })).closest('section');
    if (!section) throw new Error('規約等の区切りがない');
    expect(within(section).getByRole('link', { name: /利用規約/ })).toHaveAttribute(
      'href',
      '/terms',
    );
    expect(within(section).getByRole('link', { name: /プライバシーポリシー/ })).toHaveAttribute(
      'href',
      '/privacy',
    );
    expect(within(section).getByText('© 2026 バレいこ')).toBeInTheDocument();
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
  it('条件を選んでいるときは、数を出さず塗りの色だけで示す。読み上げには選択中と伝える', async () => {
    renderApp('/?status=open');
    const button = await screen.findByRole('button', { name: '条件（選択中）' });
    expect(button).toHaveTextContent(/^条件（選択中）$/);
    expect(button.querySelector('.sr-only')).toHaveTextContent('（選択中）');
    expect(button.className).toContain('bg-main');
    expect(button.className).not.toContain('bg-surface');
  });

  it.each([
    ['パネルの「条件をクリア」', 'panel'],
    ['選んだ条件を「すべて」に戻して探す', 'unselect'],
    ['一覧の上の「条件をクリア」', 'summary'],
  ])('%sで外すと、元の見た目に戻る', async (_, how) => {
    const user = userEvent.setup();
    renderApp('/');
    const initial = (await screen.findByRole('button', { name: '条件' })).className;

    await user.click(screen.getByRole('button', { name: '条件' }));
    await user.selectOptions(screen.getByLabelText('市町村'), '名古屋市');
    await user.click(screen.getByRole('button', { name: 'この条件で探す' }));
    const selected = await screen.findByRole('button', { name: '条件（選択中）' });
    expect(selected.className).not.toBe(initial);

    if (how === 'summary') {
      await user.click(screen.getByRole('button', { name: '条件をクリア' }));
    } else {
      await user.click(selected);
      if (how === 'panel') {
        const panel = document.getElementById('event-filter');
        if (!panel) throw new Error('条件のパネルがない');
        await user.click(within(panel).getByRole('button', { name: '条件をクリア' }));
      } else {
        await user.selectOptions(screen.getByLabelText('市町村'), '愛知県のすべて');
        await user.click(screen.getByRole('button', { name: 'この条件で探す' }));
      }
    }

    const cleared = await screen.findByRole('button', { name: '条件' });
    expect(cleared.className).toBe(initial);
    expect(cleared).toHaveTextContent(/^条件$/);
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

describe('会話の入力欄と送信ボタン（2026-11-30 ユーザーの決定）', () => {
  it('入力欄は1行で、送信ボタンと同じ44pxにそろえる', async () => {
    renderApp('/conversations/dev-conv-question', { userId: 'dev-user-a' });
    const input = await screen.findByLabelText('メッセージ');
    const send = screen.getByRole('button', { name: '送信' });

    expect(input).toHaveAttribute('rows', '1');
    expect(input.className).toContain('min-h-11');
    expect(input.className).not.toContain('min-h-12');
    expect(send.className).toContain('min-h-11');
    expect(send.className).not.toContain('min-h-13');
    expect(input.closest('div')?.className).toContain('items-end');
  });
});
