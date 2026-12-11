import { EMPTY_FILTER } from '../features/events/eventFilter';
import { render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { describe, expect, it, vi } from 'vitest';
import { notConnectedAuthRepository } from '../features/auth/repository';
import { AuthRepositoryContext } from '../features/auth/repositoryContext';
import type { AuthRepository } from '../features/auth/types';
import { EventRepositoryContext } from '../features/events/repositoryContext';
import type { EventDetail, EventRepository } from '../features/events/types';
import { appRoutes } from './App';

const EVENT: EventDetail = {
  id: 'event-1',
  title: 'テスト用の募集',
  startsAt: '2026-12-05T04:00:00Z',
  endsAt: '2026-12-05T07:00:00Z',
  area: { municipality: 'nagoya', ward: 'nakamura' },
  targetLevels: ['beginner'],
  kind: 'mixed',
  description: '説明の文章',
  belongings: null,
  capacity: 12,
  remaining: 3,
  fee: 500,
  hostNickname: 'そら',
  state: 'open',
  isHost: false,
  myApplication: null,
  hostSummary: null,
  websiteUrl: null,
  photos: [],
  thumbnailUrl: null,
};

/** 未ログインのまま変わらない窓口。 */
const guestAuth: AuthRepository = {
  getViewer: () => Promise.resolve(null),
  onViewerChange: () => () => undefined,
  signIn: () => Promise.reject(new Error('使わない')),
  signUp: () => Promise.reject(new Error('使わない')),
  verifyEmail: () => Promise.reject(new Error('使わない')),
  resendVerification: () => Promise.reject(new Error('使わない')),
  requestPasswordReset: () => Promise.reject(new Error('使わない')),
  requestPasswordChange: () => Promise.reject(new Error('使わない')),
  verifyPasswordReset: () => Promise.reject(new Error('使わない')),
  updatePassword: () => Promise.reject(new Error('使わない')),
  signOut: () => Promise.resolve(),
  getTotpFactorId: () => Promise.resolve(null),
  enrollTotp: () => Promise.reject(new Error('使わない')),
  verifyTotp: () => Promise.reject(new Error('使わない')),
};

function createRepository(overrides: Partial<EventRepository> = {}): EventRepository {
  return {
    listEvents: () => Promise.resolve({ items: [EVENT], total: 1 }),
    getEvent: (id) => Promise.resolve(id === EVENT.id ? EVENT : null),
    getLocation: () => Promise.resolve(null),
    createEvent: () => Promise.reject(new Error('使わない')),
    getMyEvents: () => Promise.resolve([]),
    cancelEvent: () => Promise.reject(new Error('使わない')),
    hideMyEvent: () => Promise.reject(new Error('使わない')),
    hasHostedEvents: () => Promise.resolve(false),
    refreshPhotoUrl: () => Promise.resolve(null),
    ...overrides,
  };
}

function renderApp(path: string, repository = createRepository()) {
  render(
    <AuthRepositoryContext value={guestAuth}>
      <EventRepositoryContext value={repository}>
        <RouterProvider router={createMemoryRouter(appRoutes, { initialEntries: [path] })} />
      </EventRepositoryContext>
    </AuthRepositoryContext>,
  );
}

describe('募集一覧', () => {
  it('募集を表示し、選ぶと詳細へ移動する', async () => {
    const user = userEvent.setup({ delay: null });
    renderApp('/');

    const link = await screen.findByRole('link', { name: EVENT.title });
    const card = link.closest('article');
    if (!card) throw new Error('募集のカードがありません。');
    expect(within(card).getByText('募集中')).toBeInTheDocument();
    expect(within(card).getByText('残り3／12人')).toBeInTheDocument();

    await user.click(link);

    expect(await screen.findByRole('heading', { level: 1, name: EVENT.title })).toBeInTheDocument();
  });

  it('募集がない場合の案内を表示する', async () => {
    renderApp(
      '/',
      createRepository({ listEvents: () => Promise.resolve({ items: [], total: 0 }) }),
    );

    expect(await screen.findByText('募集はまだありません')).toBeInTheDocument();
  });

  it('失敗した場合は、やり直せる', async () => {
    const user = userEvent.setup({ delay: null });
    const list = vi
      .fn<EventRepository['listEvents']>()
      .mockRejectedValueOnce(new Error('失敗'))
      .mockResolvedValue({ items: [EVENT], total: 1 });
    renderApp('/', createRepository({ listEvents: list }));

    expect(await screen.findByRole('alert')).toHaveTextContent('募集を読み込めませんでした');
    await user.click(screen.getByRole('button', { name: 'もう一度読み込む' }));

    expect(await screen.findByRole('link', { name: EVENT.title })).toBeInTheDocument();
  });

  it('1ページ10件で分け、ページを選ぶと条件を残したまま次のページを読み込む', async () => {
    const user = userEvent.setup({ delay: null });
    const next = { ...EVENT, id: 'event-2', title: '2ページ目の募集' };
    const list = vi
      .fn<EventRepository['listEvents']>()
      .mockResolvedValueOnce({ items: [EVENT], total: 11 })
      .mockResolvedValueOnce({ items: [next], total: 11 });
    renderApp('/?city=toyohashi', createRepository({ listEvents: list }));

    const pages = await screen.findByRole('navigation', { name: 'ページ' });
    expect(within(pages).getByText('1').closest('[aria-current="page"]')).not.toBeNull();
    await user.click(within(pages).getByRole('link', { name: 'ページ2' }));

    expect(await screen.findByRole('link', { name: next.title })).toBeInTheDocument();
    expect(list).toHaveBeenLastCalledWith({
      filter: { ...EMPTY_FILTER, municipality: 'toyohashi' },
      page: 2,
    });
  });

  it('1ページに収まる場合は、ページの選択を出さない', async () => {
    renderApp('/', createRepository());
    await screen.findByRole('link', { name: EVENT.title });
    expect(screen.queryByRole('navigation', { name: 'ページ' })).not.toBeInTheDocument();
  });

  it('受付中と満員は、札と残り枠の文字で分けて示す', async () => {
    const full: EventDetail = {
      ...EVENT,
      id: 'event-full',
      title: '満員の募集',
      remaining: 0,
      state: 'full',
    };
    renderApp(
      '/',
      createRepository({
        listEvents: () => Promise.resolve({ items: [EVENT, full], total: 2 }),
      }),
    );

    const openCard = (await screen.findByRole('link', { name: EVENT.title })).closest('article');
    const fullCard = screen.getByRole('link', { name: full.title }).closest('article');
    if (!openCard || !fullCard) throw new Error('募集のカードがありません');
    expect(within(openCard).getByText('募集中')).toBeInTheDocument();
    expect(within(openCard).getByText('残り3／12人')).toBeInTheDocument();
    expect(within(fullCard).getByText('満員')).toBeInTheDocument();
    expect(within(fullCard).getByText('満員（募集12人）')).toBeInTheDocument();
  });
});

describe('募集詳細（未ログイン）', () => {
  it('公開する項目を、決めた順に表示する', async () => {
    renderApp('/events/event-1');

    expect(await screen.findByText('12月5日（土）13:00〜16:00')).toBeInTheDocument();
    expect(screen.getAllByRole('term').map((term) => term.textContent)).toEqual([
      '開催日時',
      '開催地',
      '残り枠',
      '参加費',
      '対象レベル',
      '種別',
    ]);
    expect(screen.getByText('混合')).toBeInTheDocument();
  });

  it('住所は、承認された人だけに表示することを示す', async () => {
    renderApp('/events/event-1');

    expect(await screen.findByText('参加が承認された人だけに表示されます。')).toBeInTheDocument();
  });

  it('受付中は、ログインと新規登録へ移動できる。ログイン後の戻り先を付ける', async () => {
    renderApp('/events/event-1');

    const links = await screen.findAllByRole('link', { name: 'ログインして応募する' });
    for (const link of links) {
      expect(link).toHaveAttribute('href', '/login?next=%2Fevents%2Fevent-1');
    }
  });

  it('主催者向けの住所と操作は出さない', async () => {
    const getLocation = vi.fn<EventRepository['getLocation']>();
    renderApp('/events/event-1', createRepository({ getLocation }));

    await screen.findByRole('heading', { level: 1, name: EVENT.title });
    expect(screen.queryByRole('link', { name: '応募者を見る' })).not.toBeInTheDocument();
    expect(getLocation).not.toHaveBeenCalled();
  });

  it.each([
    ['closed', '受付は終了しました。'],
    ['ongoing', '開催中のため、応募できません。'],
  ] as const)('%s では応募の操作を出さず、理由を示す', async (state, reason) => {
    renderApp(
      '/events/event-1',
      createRepository({ getEvent: () => Promise.resolve({ ...EVENT, state }) }),
    );

    expect((await screen.findAllByText(reason)).length).toBeGreaterThan(0);
    expect(screen.queryByRole('link', { name: 'ログインして応募する' })).not.toBeInTheDocument();
  });

  it('満員でも、主催者が判断することを添えて応募の操作を出す', async () => {
    renderApp(
      '/events/event-1',
      createRepository({ getEvent: () => Promise.resolve({ ...EVENT, state: 'full' }) }),
    );

    expect(
      (await screen.findAllByText('満員です。応募すると主催者が判断します。')).length,
    ).toBeGreaterThan(0);
    expect(screen.getAllByRole('link', { name: 'ログインして応募する' }).length).toBeGreaterThan(0);
  });

  it('見られない募集は、ページがない場合と同じ表示にする', async () => {
    renderApp('/events/unknown');

    expect(await screen.findByText('ページが見つかりません')).toBeInTheDocument();
  });
});

describe('ページがない場合', () => {
  it('知らないアドレスでは、ページがないことを示す', () => {
    renderApp('/unknown');

    expect(screen.getByText('ページが見つかりません')).toBeInTheDocument();
  });
});

describe('本番用のビルドの認証', () => {
  function renderWithoutAuth(path: string) {
    render(
      <AuthRepositoryContext value={notConnectedAuthRepository}>
        <EventRepositoryContext value={createRepository()}>
          <RouterProvider router={createMemoryRouter(appRoutes, { initialEntries: [path] })} />
        </EventRepositoryContext>
      </AuthRepositoryContext>,
    );
  }

  it('ログインは「接続していません」になる', async () => {
    const user = userEvent.setup({ delay: null });
    renderWithoutAuth('/login');

    await user.type(await screen.findByLabelText(/メールアドレス/), 'test@example.com');
    await user.type(screen.getByLabelText(/パスワード/), 'abcdefghij');
    await user.click(screen.getByRole('button', { name: 'ログイン' }));

    expect(await screen.findByRole('alert')).toHaveTextContent(
      '今はログインできません。認証の仕組みに接続していません。',
    );
  });

  it('メール認証のリンクも「接続していません」になる', async () => {
    renderWithoutAuth('/auth/confirm?token=dev-verify-success');

    expect(await screen.findByRole('alert')).toHaveTextContent('認証の仕組みに接続していません');
  });
});
