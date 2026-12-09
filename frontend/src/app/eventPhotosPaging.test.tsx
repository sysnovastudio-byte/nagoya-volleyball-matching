import { fireEvent, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { PhotoResult } from '../features/events/photoProcessing';
import { findToast, renderApp } from '../test/renderApp';

// 画像の縮小は jsdom で動かないため、縮小した結果だけを返す
const processPhoto = vi.hoisted(() => vi.fn<(file: File) => Promise<PhotoResult>>());
vi.mock('../features/events/photoProcessing', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../features/events/photoProcessing')>()),
  processPhoto,
}));

let photoCount = 0;
beforeEach(() => {
  processPhoto.mockImplementation((file) => {
    photoCount += 1;
    return Promise.resolve({
      status: 'ok',
      photo: {
        key: `test-photo-${String(photoCount)}`,
        blob: new Blob([file.name], { type: 'image/jpeg' }),
        contentType: 'image/jpeg',
        width: 1600,
        height: 1200,
        previewUrl: `blob:test/${file.name}`,
        thumbnail: {
          blob: new Blob([file.name], { type: 'image/jpeg' }),
          width: 320,
          height: 240,
          previewUrl: `blob:test/thumb-${file.name}`,
        },
      },
    });
  });
});

function jstDate(daysFromNow: number) {
  const date = new Date(Date.now() + 9 * 60 * 60 * 1000);
  date.setUTCDate(date.getUTCDate() + daysFromNow);
  return date.toISOString().slice(0, 10);
}

async function fillValidForm(user: ReturnType<typeof userEvent.setup>) {
  await user.type(screen.getByLabelText(/タイトル/), '写真つきの練習会');
  fireEvent.change(screen.getByLabelText('日付'), { target: { value: jstDate(7) } });
  await user.selectOptions(screen.getByLabelText('開始時刻'), '13:00');
  await user.selectOptions(screen.getByLabelText(/終了時刻/), '16:00');
  await user.selectOptions(screen.getByLabelText(/開催地/), '名古屋市');
  await user.selectOptions(screen.getByLabelText(/^区/), '中区');
  await user.click(screen.getByLabelText('初心者'));
  await user.type(screen.getByLabelText(/募集人数/), '8');
  await user.type(screen.getByLabelText(/参加費/), '300');
  await user.type(screen.getByLabelText(/開催場所住所/), 'ダミー住所Q（架空）');
}

const photo = (name: string) => new File(['x'], name, { type: 'image/jpeg' });

describe('募集一覧のページ分け（1ページ10件）', () => {
  it('ページを選ぶと、次の10件を示す。1ページ目に戻れる', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/');
    expect(await screen.findAllByRole('article')).toHaveLength(10);
    const pages = screen.getByRole('navigation', { name: 'ページ' });

    await user.click(within(pages).getByRole('link', { name: '次へ' }));
    await waitFor(() => {
      expect(screen.getAllByRole('article')).toHaveLength(8);
    });
    await user.click(
      within(screen.getByRole('navigation', { name: 'ページ' })).getByRole('link', {
        name: 'ページ1',
      }),
    );
    await waitFor(() => {
      expect(screen.getAllByRole('article')).toHaveLength(10);
    });
  });

  it('ページの選択は、一覧の下にも置く', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/');
    const bottom = await screen.findByRole('navigation', { name: 'ページ（一覧の下）' });
    await user.click(within(bottom).getByRole('link', { name: 'ページ2' }));
    await waitFor(() => {
      expect(screen.getAllByRole('article')).toHaveLength(8);
    });
  });

  it('絞り込むと1ページ目に戻る', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/?page=2');
    await waitFor(() => {
      expect(screen.getAllByRole('article')).toHaveLength(8);
    });
    await user.click(screen.getByRole('button', { name: '条件' }));
    await user.selectOptions(screen.getByLabelText('市町村'), '豊橋市');
    await user.click(screen.getByRole('button', { name: 'この条件で探す' }));

    await waitFor(() => {
      expect(screen.getAllByRole('article')).toHaveLength(10);
    });
    expect(
      within(screen.getByRole('navigation', { name: 'ページ' }))
        .getByText('1')
        .closest('[aria-current="page"]'),
    ).not.toBeNull();
  });

  it('ない番号のページでは、1ページ目への移動を示す', async () => {
    renderApp('/?page=9');
    expect(await screen.findByText('このページに募集はありません')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: '1ページ目へ' })).toHaveAttribute('href', '/');
  });
});

describe('サークルのホームページ', () => {
  it('ドメイン名を示し、外部のページとして開く', async () => {
    renderApp('/events/dev-beginner-afternoon');
    const link = await screen.findByRole('link', { name: /example\.com/ });
    expect(link).toHaveTextContent('example.com');
    expect(link).toHaveAttribute('href', 'https://www.example.com/volleyball-circle');
    expect(link).toHaveAttribute('target', '_blank');
    expect(link).toHaveAttribute('rel', 'noopener noreferrer nofollow');
  });

  it('募集作成では https のURLだけを受け付ける', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    await fillValidForm(user);
    await user.type(screen.getByLabelText(/サークルのホームページ/), 'http://example.com');
    await user.click(screen.getByRole('button', { name: '内容を確認する' }));

    expect(screen.getByLabelText(/サークルのホームページ/)).toHaveAccessibleDescription(
      /「https:\/\/」で始まるURLを入力してください。/,
    );
  });
});

describe('募集の写真', () => {
  it('写真を載せるときは、写っている人の同意の確認を必須にする', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    await fillValidForm(user);

    // 同意の欄は、写真を選ぶまで出さない
    expect(screen.queryByLabelText(/写っている人の同意を得ています/)).not.toBeInTheDocument();
    await user.upload(screen.getByLabelText(/写真を選ぶ/), photo('a.jpg'));
    expect(await screen.findByRole('img', { name: '写真1' })).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: '内容を確認する' }));

    expect(screen.getByLabelText(/写っている人の同意を得ています/)).toHaveFocus();
    expect(
      screen.getByText('写っている人の同意を得ていることを確認してください。'),
    ).toBeInTheDocument();
  });

  it('3枚まで載せられ、公開すると募集詳細に示す', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    await fillValidForm(user);
    await user.type(screen.getByLabelText(/サークルのホームページ/), 'https://circle.example.org/');

    await user.upload(screen.getByLabelText(/写真を選ぶ/), [
      photo('a.jpg'),
      photo('b.jpg'),
      photo('c.jpg'),
      photo('d.jpg'),
    ]);
    expect(await screen.findByText('写真は3枚までです。')).toBeInTheDocument();
    expect(screen.getAllByRole('img', { name: /^写真\d$/ })).toHaveLength(3);
    // 3枚に達したら、選ぶ欄を出さない
    expect(screen.queryByLabelText(/写真を選ぶ/)).not.toBeInTheDocument();

    await user.click(screen.getByLabelText(/写っている人の同意を得ています/));
    await user.click(screen.getByRole('button', { name: '内容を確認する' }));
    const confirm = screen.getByRole('region', { name: '公開前の確認' });
    expect(within(confirm).getAllByRole('img')).toHaveLength(3);
    await user.click(screen.getByRole('button', { name: '公開する' }));

    expect(await findToast()).toHaveTextContent('募集を公開しました。');
    const photos = await screen.findByRole('region', { name: 'チームの雰囲気' });
    expect(within(photos).getAllByRole('img')).toHaveLength(3);

    expect(screen.getByRole('link', { name: /circle\.example\.org/ })).toHaveAttribute(
      'rel',
      'noopener noreferrer nofollow',
    );

    // 一覧のカードには、1枚目の小さい版を示す
    await user.click(screen.getAllByRole('link', { name: 'ホーム' })[0] ?? document.body);
    const card = (await screen.findByRole('link', { name: '写真つきの練習会' })).closest('article');
    if (!card) throw new Error('カードがありません。');
    expect(card.querySelector('img')).toHaveAttribute('src', 'blob:test/thumb-a.jpg');
  });

  it('2枚の後にさらに2枚を選ぶと、3枚目までだけを受け付ける', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });

    await user.upload(screen.getByLabelText(/写真を選ぶ/), [photo('a.jpg'), photo('b.jpg')]);
    expect(await screen.findAllByRole('img', { name: /^写真\d$/ })).toHaveLength(2);
    expect(screen.queryByText('写真は3枚までです。')).not.toBeInTheDocument();

    await user.upload(screen.getByLabelText(/写真を選ぶ/), [photo('c.jpg'), photo('d.jpg')]);
    expect(await screen.findByText('写真は3枚までです。')).toBeInTheDocument();
    const images = screen.getAllByRole('img', { name: /^写真\d$/ });
    expect(images.map((image) => image.getAttribute('src'))).toEqual([
      'blob:test/a.jpg',
      'blob:test/b.jpg',
      'blob:test/c.jpg',
    ]);
    expect(screen.queryByLabelText(/写真を選ぶ/)).not.toBeInTheDocument();
  });

  it('取り除くと、同意の確認も外れる', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    await user.upload(screen.getByLabelText(/写真を選ぶ/), photo('a.jpg'));
    await user.click(await screen.findByLabelText(/写っている人の同意を得ています/));
    await user.click(screen.getByRole('button', { name: '写真1を取り除く' }));

    expect(screen.queryByRole('img', { name: '写真1' })).not.toBeInTheDocument();
    await user.upload(screen.getByLabelText(/写真を選ぶ/), photo('b.jpg'));
    expect(await screen.findByLabelText(/写っている人の同意を得ています/)).not.toBeChecked();
  });

  it('縮小できなかった写真は、理由を示して入れない', async () => {
    processPhoto.mockResolvedValueOnce({ status: 'rejected', reason: 'type' });
    const user = userEvent.setup({ delay: null });
    renderApp('/events/new', { userId: 'dev-user-a' });
    await screen.findByRole('heading', { level: 1, name: '募集を作る' });
    await user.upload(screen.getByLabelText(/写真を選ぶ/), photo('a.jpg'));

    expect(await screen.findByRole('alert')).toHaveTextContent(
      'JPEG・PNG・WebP の写真を選んでください。',
    );
    expect(screen.queryByRole('img', { name: '写真1' })).not.toBeInTheDocument();
  });
});

describe('最初からある募集の写真（ダミー）', () => {
  it('一覧のカードに1枚目の小さい版を、詳細に写真をすべて示す', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/');
    const card = (
      await screen.findByRole('link', { name: 'はじめて歓迎！土曜の午後バレー' })
    ).closest('article');
    if (!card) throw new Error('カードがない');
    expect(card.querySelector('img')?.getAttribute('src')).toContain('court-gym-thumb');

    await user.click(screen.getByRole('link', { name: 'はじめて歓迎！土曜の午後バレー' }));
    const photos = await screen.findByRole('region', { name: 'チームの雰囲気' });
    expect(within(photos).getAllByRole('img')).toHaveLength(3);
  });

  it('詳細では「チームの雰囲気」の見出しで、1枚ずつ前へ・次へで送り、端で反対側に戻る', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/events/dev-beginner-afternoon');
    const section = await screen.findByRole('region', { name: 'チームの雰囲気' });
    expect(within(section).getByRole('heading', { level: 2 })).toHaveTextContent('チームの雰囲気');
    const prev = within(section).getByRole('button', { name: /前へ/ });
    const next = within(section).getByRole('button', { name: /次へ/ });
    const current = () =>
      within(section)
        .getByRole('list', { name: '写真' })
        .querySelector('[aria-current="true"] img');

    expect(section).toHaveTextContent('1／3枚');
    expect(prev).toBeEnabled();
    expect(current()).toHaveAccessibleName('募集の写真（1枚目）');

    // 最初の前は最後（無限ループ。2026-11-30 ユーザーの決定）
    await user.click(prev);
    expect(section).toHaveTextContent('3／3枚');
    expect(current()).toHaveAccessibleName('募集の写真（3枚目）');

    // 最後の次は最初
    await user.click(next);
    expect(section).toHaveTextContent('1／3枚');
    await user.click(next);
    expect(section).toHaveTextContent('2／3枚');
    expect(next).toBeEnabled();
  });

  it('端の写しは読み上げず、写真の数に数えない', async () => {
    renderApp('/events/dev-beginner-afternoon');
    const section = await screen.findByRole('region', { name: 'チームの雰囲気' });
    const list = within(section).getByRole('list', { name: '写真' });
    expect(list.querySelectorAll('li')).toHaveLength(5);
    expect(list.querySelectorAll('li[aria-hidden="true"]')).toHaveLength(2);
    expect(within(section).getAllByRole('img')).toHaveLength(3);
  });

  it('写真が1枚の募集では、前へ・次へを出さない', async () => {
    renderApp('/events/dev-family-morning');
    const section = await screen.findByRole('region', { name: 'チームの雰囲気' });
    expect(within(section).getAllByRole('img')).toHaveLength(1);
    expect(within(section).queryByRole('button')).not.toBeInTheDocument();
  });

  it('写真がない募集では、「チームの雰囲気」を出さない', async () => {
    renderApp('/events/dev-easy-morning');
    await screen.findByRole('heading', { level: 1 });
    expect(screen.queryByRole('region', { name: 'チームの雰囲気' })).not.toBeInTheDocument();
  });
});

describe('通知の削除', () => {
  it('自分の通知を削除すると一覧から消え、未読の数も変わる', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/notifications', { userId: 'dev-user-a' });
    const buttons = await screen.findAllByRole('button', { name: /^この通知を削除する/ });
    const before = buttons.length;
    const first = buttons[0];
    if (!first) throw new Error('通知がありません。');

    await user.click(first);
    expect(await findToast()).toHaveTextContent('通知を削除しました。');
    await waitFor(() => {
      expect(screen.getAllByRole('button', { name: /^この通知を削除する/ })).toHaveLength(
        before - 1,
      );
    });
  });
});

describe('応募一覧からの削除', () => {
  it('キャンセルした応募は、確認のうえ一覧から削除できる', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/activity', { userId: 'dev-user-a' });
    const section = await screen.findByRole('region', { name: '応募一覧' });
    const item = (await within(section).findByRole('link', { name: '日曜朝のゆるバレー' })).closest(
      'li',
    );
    if (!item) throw new Error('応募がありません。');

    await user.click(within(item).getByRole('button', { name: '一覧から削除する' }));
    const group = within(item).getByRole('group', { name: '応募一覧からの削除の確認' });
    await user.click(within(group).getByRole('button', { name: '一覧から削除する' }));

    expect(await findToast()).toHaveTextContent('応募一覧から削除しました。');
    await waitFor(() => {
      expect(
        within(section).queryByRole('link', { name: '日曜朝のゆるバレー' }),
      ).not.toBeInTheDocument();
    });
  });

  it('承認待ち・承認済みの応募には、削除を出さない', async () => {
    renderApp('/activity', { userId: 'dev-user-a' });
    const section = await screen.findByRole('region', { name: '応募一覧' });
    for (const title of ['平日夜にしっかり動く会', '家族や友人と楽しむ午前バレー']) {
      const item = (await within(section).findByRole('link', { name: title })).closest('li');
      if (!item) throw new Error('応募がありません。');
      expect(
        within(item).queryByRole('button', { name: '一覧から削除する' }),
      ).not.toBeInTheDocument();
    }
  });
});
