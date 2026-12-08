import type { SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseApplicationRepository } from './supabaseApplicationRepository';

type Rpc = (name: string, args: Record<string, unknown>) => { data?: unknown; error?: unknown };

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(rpc: Rpc, { signedIn = true } = {}) {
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
  } as unknown as SupabaseClient;
}

const rejectWith = (message: string) => () => ({ error: { code: 'P0001', message } });

describe('createSupabaseApplicationRepository', () => {
  it.each([
    ['application_limit', 'attemptLimit'],
    ['reapply_not_allowed', 'notReapplicable'],
    ['already_applied', 'alreadyApplied'],
    ['event_closed', 'notAccepting'],
    ['counterpart_unavailable', 'notAllowed'],
    ['own_event', 'ownEvent'],
    ['profile_required', 'profileRequired'],
    ['rate_limited', 'rateLimited'],
  ])('応募：DB の %s を画面の理由 %s に変える', async (message, reason) => {
    const repository = createSupabaseApplicationRepository(fakeClient(rejectWith(message)));
    await expect(repository.applyToEvent('e1')).resolves.toEqual({ status: 'rejected', reason });
  });

  it('応募：表にない失敗は例外にする', async () => {
    const repository = createSupabaseApplicationRepository(
      fakeClient(() => ({ error: { code: '57014', message: 'canceling statement' } })),
    );
    await expect(repository.applyToEvent('e1')).rejects.toMatchObject({ code: '57014' });
  });

  it('承認：満員で定員を増やすときは、新しい定員を渡す。増やしたかは DB の結果で返す', async () => {
    const rpc = vi.fn<Rpc>(() => ({ data: [{ capacity_increased: true, capacity: 11 }] }));
    const repository = createSupabaseApplicationRepository(fakeClient(rpc));

    await expect(repository.approveApplication('a1', { expandCapacityTo: 11 })).resolves.toEqual({
      status: 'done',
      capacityIncreased: true,
      capacity: 11,
    });
    expect(rpc).toHaveBeenCalledWith('approve_application', {
      p_participant_id: 'a1',
      p_new_capacity: 11,
    });

    for (const [message, reason] of [
      ['capacity_full', 'full'],
      ['capacity_max', 'capacityLimit'],
      ['invalid_status', 'notPending'],
    ] as const) {
      const rejected = createSupabaseApplicationRepository(fakeClient(rejectWith(message)));
      await expect(rejected.approveApplication('a1')).resolves.toEqual({
        status: 'rejected',
        reason,
      });
    }
  });

  it('承認の取り消し・キャンセル・取り下げ・削除：DB の理由を画面の理由に変える', async () => {
    const repository = (message: string) =>
      createSupabaseApplicationRepository(fakeClient(rejectWith(message)));

    await expect(repository('invalid_reason').revokeApproval('a1', 'other')).resolves.toEqual({
      status: 'rejected',
      reason: 'reasonRequired',
    });
    await expect(repository('invalid_status').cancelParticipation('a1')).resolves.toEqual({
      status: 'rejected',
      reason: 'invalidState',
    });
    await expect(repository('event_closed').retractApplication('a1')).resolves.toEqual({
      status: 'rejected',
      reason: 'notAccepting',
    });
    await expect(repository('not_hideable').hideParticipation('a1')).resolves.toEqual({
      status: 'rejected',
      reason: 'notHideable',
    });
  });

  const head = {
    id: 'e1',
    title: '練習',
    starts_at: 's',
    ends_at: 'e',
    state: 'full',
    is_hidden: false,
    is_host: true,
    capacity: 10,
    approved_count: 10,
  };

  it('応募者一覧：募集の見出しと応募者をまとめ、退会した人は名前を出さない', async () => {
    const applicant = {
      participant_id: 'a1',
      user_id: 'u2',
      status: 'pending',
      applied_at: 't',
      nickname: 'はなこ',
      experience_level: 'beginner',
      bio: null,
      gender: null,
      age_group: '30s',
      is_withdrawn: false,
    };
    const rpc: Rpc = (name) =>
      name === 'get_event'
        ? { data: [head] }
        : {
            data: [
              applicant,
              { ...applicant, participant_id: 'a2', user_id: 'u3', is_withdrawn: true },
            ],
          };
    const result = await createSupabaseApplicationRepository(fakeClient(rpc)).listApplicants('e1');

    expect(result).toEqual({
      status: 'ready',
      list: {
        event: {
          id: 'e1',
          title: '練習',
          startsAt: 's',
          endsAt: 'e',
          state: 'full',
          capacity: 10,
          approvedCount: 10,
          canDecide: true,
        },
        applicants: [
          {
            applicationId: 'a1',
            status: 'pending',
            appliedAt: 't',
            profile: {
              userId: 'u2',
              isWithdrawn: false,
              nickname: 'はなこ',
              experienceLevel: 'beginner',
              bio: null,
              ageGroup: 'thirties',
              gender: null,
            },
          },
          {
            applicationId: 'a2',
            status: 'pending',
            appliedAt: 't',
            profile: { userId: 'u3', isWithdrawn: true },
          },
        ],
      },
    });
  });

  it('応募者一覧：主催者でない・非表示・ない募集を分ける', async () => {
    const list = (row: unknown) =>
      createSupabaseApplicationRepository(
        fakeClient(() => ({ data: row ? [row] : [] })),
      ).listApplicants('e1');

    await expect(list({ ...head, is_host: false })).resolves.toEqual({
      status: 'forbidden',
      reason: 'notHost',
    });
    await expect(list({ ...head, is_hidden: true, title: null, state: 'hidden' })).resolves.toEqual(
      {
        status: 'forbidden',
        reason: 'hidden',
      },
    );
    await expect(list(null)).resolves.toEqual({ status: 'notFound' });
  });

  it('自分の応募：非表示の募集は開催日時だけにする。未ログインは問い合わせない', async () => {
    const rpc = vi.fn<Rpc>(() => ({
      data: [
        {
          participant_id: 'a1',
          event_id: 'e1',
          status: 'approved',
          is_hidden: true,
          title: null,
          starts_at: 's',
          ends_at: 'e',
          state: null,
        },
      ],
    }));
    await expect(
      createSupabaseApplicationRepository(fakeClient(rpc)).getMyParticipations(),
    ).resolves.toEqual([
      {
        applicationId: 'a1',
        status: 'approved',
        event: { hidden: true, startsAt: 's', endsAt: 'e' },
      },
    ]);

    rpc.mockClear();
    await expect(
      createSupabaseApplicationRepository(
        fakeClient(rpc, { signedIn: false }),
      ).getMyParticipations(),
    ).resolves.toEqual([]);
    expect(rpc).not.toHaveBeenCalled();
  });
});
