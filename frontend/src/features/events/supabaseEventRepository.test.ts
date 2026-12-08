import { FunctionsHttpError, type SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { EMPTY_FILTER } from './eventFilter';
import { PhotoUploadError } from './photoUploadError';
import { createSupabaseEventRepository } from './supabaseEventRepository';
import type { CreateEventInput } from './types';

type Rpc = (name: string, args: Record<string, unknown>) => { data?: unknown; error?: unknown };

/** 使う関数だけを持つ偽の Supabase のクライアント。期限付きURLは置き場所の前に signed: を付ける。 */
function fakeClient(rpc: Rpc, { signedIn = true, invoke = vi.fn() } = {}) {
  return {
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: signedIn ? { user: { id: 'u1' } } : null },
          error: null,
        }),
    },
    rpc: (name: string, args: Record<string, unknown> = {}) => {
      const { data = null, error = null } = rpc(name, args);
      return Promise.resolve({ data, error });
    },
    storage: {
      from: () => ({
        createSignedUrl: (path: string) =>
          Promise.resolve({ data: { signedUrl: `resigned:${path}` }, error: null }),
        createSignedUrls: (paths: string[]) =>
          Promise.resolve({
            data: paths.map((path) => ({ path, signedUrl: `signed:${path}`, error: null })),
            error: null,
          }),
      }),
    },
    functions: { invoke },
  } as unknown as SupabaseClient;
}

const row = (id: string, extra: Record<string, unknown> = {}) => ({
  id,
  title: `募集${id}`,
  starts_at: '2026-12-20T10:00:00+00:00',
  ends_at: '2026-12-20T12:00:00+00:00',
  municipality: 'nagoya',
  ward: 'naka',
  target_levels: ['beginner'],
  kind: null,
  description: null,
  belongings: null,
  capacity: 10,
  remaining: 8,
  fee: 500,
  host_nickname: 'たろう',
  state: 'open',
  ...extra,
});

describe('createSupabaseEventRepository', () => {
  it('一覧：条件と位置を渡し、1枚目の小さい版の期限付きURLを付ける', async () => {
    const rpc = vi.fn<Rpc>(() => ({
      data: [row('e1', { thumbnail_path: 'e1/p_thumb.jpg', total_count: 11 })],
    }));
    const repository = createSupabaseEventRepository(fakeClient(rpc));

    const result = await repository.listEvents({
      filter: { ...EMPTY_FILTER, municipality: 'nagoya', ward: 'naka', availability: 'open' },
      page: 2,
    });

    expect(rpc).toHaveBeenCalledWith('list_events', {
      p_date_from: null,
      p_date_to: null,
      p_municipality: 'nagoya',
      p_ward: 'naka',
      p_availability: 'open',
      p_limit: 10,
      p_offset: 10,
    });
    expect(result.total).toBe(11);
    expect(result.items[0]).toMatchObject({
      id: 'e1',
      area: { municipality: 'nagoya', ward: 'naka' },
      thumbnailUrl: 'signed:e1/p_thumb.jpg',
    });
  });

  it('一覧：範囲の外のページは、最初のページを取り直して総数を返す（docs/13 の8-1 の #6）', async () => {
    const rpc = vi.fn<Rpc>((_, args) => ({
      data: args.p_offset === 0 ? [row('e1', { thumbnail_path: null, total_count: 3 })] : [],
    }));
    const repository = createSupabaseEventRepository(fakeClient(rpc));

    await expect(repository.listEvents({ page: 5 })).resolves.toEqual({ items: [], total: 3 });
  });

  it('詳細：非表示の募集は null。主催者には人数を返す', async () => {
    const hidden = createSupabaseEventRepository(
      fakeClient(() => ({ data: [{ ...row('e1'), is_hidden: true, photos: [] }] })),
    );
    await expect(hidden.getEvent('e1')).resolves.toBeNull();

    const host = createSupabaseEventRepository(
      fakeClient(() => ({
        data: [
          {
            ...row('e1'),
            website_url: null,
            is_hidden: false,
            is_host: true,
            my_application_id: null,
            my_application_status: null,
            my_can_reapply: false,
            approved_count: 2,
            pending_count: 1,
            photos: [
              {
                id: 'p1',
                storage_path: 'e1/p1.jpg',
                width: 800,
                height: 600,
                thumbnail_path: 'e1/p1_thumb.jpg',
              },
            ],
          },
        ],
      })),
    );
    await expect(host.getEvent('e1')).resolves.toMatchObject({
      isHost: true,
      myApplication: null,
      hostSummary: { approvedCount: 2, pendingCount: 1 },
      thumbnailUrl: 'signed:e1/p1_thumb.jpg',
      photos: [{ id: 'p1', url: 'signed:e1/p1.jpg', thumbnailUrl: 'signed:e1/p1_thumb.jpg' }],
    });
  });

  const photo = () => ({
    key: 'k',
    blob: new Blob(['x']),
    width: 800,
    height: 600,
    previewUrl: '',
    contentType: 'image/jpeg' as const,
    thumbnail: { blob: new Blob(['y']), width: 320, height: 240, previewUrl: '' },
  });
  const input: CreateEventInput = {
    clientRequestId: '00000000-0000-4000-8000-000000000001',
    title: '練習',
    startsAt: '2026-12-20T10:00:00.000Z',
    endsAt: '2026-12-20T12:00:00.000Z',
    area: { municipality: 'nagoya', ward: 'naka' },
    targetLevels: ['beginner'],
    kind: null,
    description: null,
    belongings: null,
    capacity: 10,
    fee: 500,
    location: { venueName: null, address: '名古屋市中区', note: null },
    websiteUrl: null,
    photos: [photo(), photo(), photo()],
    photoConsent: true,
  };

  it('作成：やり直したときは、置き済みの写真の次から置く', async () => {
    const invoke = vi.fn().mockResolvedValue({ data: {}, error: null });
    const rpc: Rpc = (name) =>
      name === 'create_event'
        ? { data: 'e1' }
        : { data: [{ ...row('e1'), is_hidden: false, photos: [{}] }] };
    const repository = createSupabaseEventRepository(fakeClient(rpc, { invoke }));

    await expect(repository.createEvent(input)).resolves.toEqual({
      status: 'created',
      eventId: 'e1',
    });
    expect(invoke).toHaveBeenCalledTimes(2);
  });

  it('作成：写真の同意がなければ、募集を作らずに断る', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const repository = createSupabaseEventRepository(fakeClient(rpc));

    await expect(repository.createEvent({ ...input, photoConsent: false })).resolves.toEqual({
      status: 'rejected',
      reason: 'invalid',
    });
    expect(rpc).not.toHaveBeenCalled();
  });

  it.each([
    ['rate_limited', 'rateLimited'],
    ['profile_required', 'profileRequired'],
    ['event_in_past', 'invalid'],
  ])('作成：DB の %s を画面の理由に変える', async (message, reason) => {
    const repository = createSupabaseEventRepository(
      fakeClient(() => ({ error: { code: 'P0001', message } })),
    );
    await expect(repository.createEvent({ ...input, photos: [] })).resolves.toEqual({
      status: 'rejected',
      reason,
    });
  });

  it('中止・一覧からの削除：DB の理由を画面の理由に変える', async () => {
    const repository = createSupabaseEventRepository(
      fakeClient((name) => ({
        error: {
          code: 'P0001',
          message: name === 'cancel_event' ? 'not_cancellable' : 'event_not_found',
        },
      })),
    );
    await expect(repository.cancelEvent('e1')).resolves.toEqual({
      status: 'rejected',
      reason: 'notCancellable',
    });
    await expect(repository.hideMyEvent('e1')).resolves.toEqual({
      status: 'rejected',
      reason: 'notFound',
    });
  });

  it('自分の募集：50件ずつ全部を取り、非表示は開催日時だけにする', async () => {
    const rows = Array.from({ length: 51 }, (_, index) => ({
      id: `e${String(index)}`,
      is_hidden: index === 50,
      title: index === 50 ? null : 't',
      starts_at: 's',
      ends_at: 'e',
      state: index === 50 ? null : 'ended',
      capacity: 10,
      approved_count: 1,
      pending_count: 0,
    }));
    const rpc = vi.fn<Rpc>((_, args) => ({
      data: rows.slice(Number(args.p_offset), Number(args.p_offset) + 50),
    }));
    const events = await createSupabaseEventRepository(fakeClient(rpc)).getMyEvents();

    expect(events).toHaveLength(51);
    expect(events[50]).toEqual({ hidden: true, id: 'e50', startsAt: 's', endsAt: 'e' });
  });

  it('未ログインでは、住所・自分の募集を DB に問い合わせない', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const repository = createSupabaseEventRepository(fakeClient(rpc, { signedIn: false }));

    await expect(repository.getLocation('e1')).resolves.toBeNull();
    await expect(repository.getMyEvents()).resolves.toEqual([]);
    await expect(repository.hasHostedEvents()).resolves.toBe(false);
    expect(rpc).not.toHaveBeenCalled();
  });

  /** Edge Function の失敗の応答（supabase-js は応答を context に入れる）。 */
  const functionError = (status: number, error: string) =>
    new FunctionsHttpError(new Response(JSON.stringify({ error }), { status }));
  const created: Rpc = (name) =>
    name === 'create_event' ? { data: 'e1' } : { data: [{ ...row('e1'), photos: [] }] };

  it.each([
    [409, 'photo_not_allowed', 'notAllowed'],
    [409, 'photo_limit', 'limit'],
    [413, 'file_too_large', 'invalidPhoto'],
    [400, 'not_jpeg', 'invalidPhoto'],
  ])('作成：写真の %s %s は、やり直しても通らない理由として返す', async (status, code, reason) => {
    const invoke = vi.fn().mockResolvedValue({ data: null, error: functionError(status, code) });
    const repository = createSupabaseEventRepository(fakeClient(created, { invoke }));

    await expect(repository.createEvent(input)).resolves.toEqual({
      status: 'photoRejected',
      eventId: 'e1',
      reason,
    });
    // 断られた後の写真は送らない
    expect(invoke).toHaveBeenCalledTimes(1);
  });

  it('作成：写真の通信・サーバーの失敗は、やり直せる失敗にする', async () => {
    const invoke = vi
      .fn()
      .mockResolvedValue({ data: null, error: functionError(500, 'upload_failed') });
    const repository = createSupabaseEventRepository(fakeClient(created, { invoke }));

    await expect(repository.createEvent(input)).rejects.toBeInstanceOf(PhotoUploadError);
  });

  it('写真のURLの取り直し：期限付きURLから置き場所を読み、作り直す', async () => {
    const repository = createSupabaseEventRepository(fakeClient(() => ({})));

    await expect(
      repository.refreshPhotoUrl(
        'https://x.supabase.co/storage/v1/object/sign/event-photos/e1/p1_thumb.jpg?token=abc',
      ),
    ).resolves.toBe('resigned:e1/p1_thumb.jpg');
    await expect(repository.refreshPhotoUrl('blob:http://localhost/1')).resolves.toBeNull();
  });
});
