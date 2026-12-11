import type { SupabaseClient } from '@supabase/supabase-js';
import { describe, expect, it, vi } from 'vitest';
import { createSupabaseAdminRepository } from './supabaseAdminRepository';

type Rpc = (name: string, args: Record<string, unknown>) => { data?: unknown; error?: unknown };

/** 使う関数だけを持つ偽の Supabase のクライアント。 */
function fakeClient(
  rpc: Rpc,
  {
    signedIn = true,
    user = { role: 'admin', status: 'active' },
    aal = 'aal2',
  }: { signedIn?: boolean; user?: { role: string; status: string } | null; aal?: string } = {},
) {
  const query = {
    select: () => query,
    eq: () => query,
    maybeSingle: () => Promise.resolve({ data: user, error: null }),
  };
  return {
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: signedIn ? { user: { id: 'admin' } } : null },
          error: null,
        }),
      mfa: {
        getAuthenticatorAssuranceLevel: () =>
          Promise.resolve({ data: { currentLevel: aal }, error: null }),
      },
    },
    rpc: (name: string, args: Record<string, unknown>) => {
      const { data = null, error = null } = rpc(name, args);
      return Promise.resolve({ data, error });
    },
    from: () => query,
  } as unknown as SupabaseClient;
}

const fail =
  (message: string, code = 'P0001') =>
  () => ({ error: { code, message } });

const summary = (id: string, extra: Record<string, unknown> = {}) => ({
  id,
  kind: 'event',
  reason: 'false_information',
  status: 'in_progress',
  created_at: '2026-12-10T10:00:00Z',
  subject_nickname: 'そら',
  ...extra,
});

describe('createSupabaseAdminRepository：入口', () => {
  it('管理者で aal2 なら granted、aal1 なら mfaRequired', async () => {
    await expect(createSupabaseAdminRepository(fakeClient(() => ({}))).getAccess()).resolves.toBe(
      'granted',
    );
    await expect(
      createSupabaseAdminRepository(fakeClient(() => ({}), { aal: 'aal1' })).getAccess(),
    ).resolves.toBe('mfaRequired');
  });

  it('未ログイン・一般の利用者・停止中の管理者は forbidden', async () => {
    for (const options of [
      { signedIn: false },
      { user: { role: 'user', status: 'active' } },
      { user: { role: 'admin', status: 'suspended' } },
      { user: null },
    ]) {
      await expect(
        createSupabaseAdminRepository(fakeClient(() => ({}), options)).getAccess(),
      ).resolves.toBe('forbidden');
    }
  });

  it.each([
    ['mfa_required', 'mfaRequired'],
    ['not_allowed', 'forbidden'],
    ['auth_required', 'forbidden'],
  ])('関数の %s は denied（%s）', async (message, reason) => {
    const repository = createSupabaseAdminRepository(fakeClient(fail(message)));
    const denied = { status: 'denied', reason };
    await expect(repository.listReports('all')).resolves.toEqual(denied);
    await expect(repository.getReport('r1')).resolves.toEqual(denied);
    await expect(repository.getUser('u1')).resolves.toEqual(denied);
    await expect(repository.searchUsers('そら')).resolves.toEqual(denied);
    await expect(repository.unsuspendUser('u1', { reasonNote: 'x' })).resolves.toEqual(denied);
  });
});

describe('createSupabaseAdminRepository：通報', () => {
  it('一覧：状態の名前を変え、50件ずつ読む。対応を待つ通報は古い順にする', async () => {
    const rpc = vi.fn<Rpc>((_, args) => ({
      data: {
        open_count: 3,
        reports:
          args.p_offset === 0
            ? Array.from({ length: 50 }, (_, i) => summary(`r${i}`))
            : [summary('r50')],
      },
    }));
    const result = await createSupabaseAdminRepository(fakeClient(rpc)).listReports('inProgress');
    expect(rpc).toHaveBeenNthCalledWith(1, 'admin_list_reports', {
      p_status: 'in_progress',
      p_limit: 50,
      p_offset: 0,
    });
    expect(rpc).toHaveBeenNthCalledWith(2, 'admin_list_reports', {
      p_status: 'in_progress',
      p_limit: 50,
      p_offset: 50,
    });
    if (result.status !== 'ok') throw new Error('denied');
    expect(result.value.openCount).toBe(3);
    expect(result.value.reports).toHaveLength(51);
    expect(result.value.reports[0]).toEqual({
      id: 'r50',
      kind: 'event',
      reason: 'falseInformation',
      status: 'inProgress',
      createdAt: '2026-12-10T10:00:00Z',
      subjectNickname: 'そら',
    });
  });

  it('一覧：すべては p_status が null、新しい順のまま', async () => {
    const rpc = vi.fn<Rpc>(() => ({
      data: { open_count: 0, reports: [summary('new'), summary('old')] },
    }));
    const result = await createSupabaseAdminRepository(fakeClient(rpc)).listReports('all');
    expect(rpc).toHaveBeenCalledWith(
      'admin_list_reports',
      expect.objectContaining({ p_status: null }),
    );
    expect(result.status === 'ok' && result.value.reports.map((r) => r.id)).toEqual(['new', 'old']);
  });

  it('詳細：控え・今の募集・通報された人を画面の形にする。ない・ID の形でない値は null', async () => {
    const report = {
      ...summary('r1'),
      detail: '補足',
      snapshot: { kind: 'event', title: '練習会', description: null },
      handled_at: null,
      resolution_note: null,
      subject: { user_id: 'u1', nickname: 'そら', status: 'active' },
      event: {
        id: 'e1',
        title: '練習会',
        starts_at: '2026-12-20T10:00:00Z',
        ends_at: '2026-12-20T12:00:00Z',
        description: null,
        host_nickname: 'そら',
        state: 'hidden',
        cancels_on_hide: false,
      },
      profile: null,
    };
    const repository = createSupabaseAdminRepository(fakeClient(() => ({ data: report })));
    await expect(repository.getReport('r1')).resolves.toEqual({
      status: 'ok',
      value: {
        id: 'r1',
        kind: 'event',
        reason: 'falseInformation',
        status: 'inProgress',
        createdAt: '2026-12-10T10:00:00Z',
        subjectNickname: 'そら',
        detail: '補足',
        snapshot: { kind: 'event', title: '練習会', description: null },
        handledAt: null,
        resolutionNote: null,
        subject: { userId: 'u1', nickname: 'そら', status: 'active' },
        event: {
          id: 'e1',
          title: '練習会',
          startsAt: '2026-12-20T10:00:00Z',
          endsAt: '2026-12-20T12:00:00Z',
          description: null,
          hostNickname: 'そら',
          state: 'hidden',
          cancelsOnHide: false,
        },
        profile: null,
      },
    });

    await expect(
      createSupabaseAdminRepository(fakeClient(() => ({ data: null }))).getReport('r1'),
    ).resolves.toEqual({ status: 'ok', value: null });
    await expect(
      createSupabaseAdminRepository(fakeClient(fail('invalid uuid', '22P02'))).getReport('x'),
    ).resolves.toEqual({ status: 'ok', value: null });
  });

  it('状態の記録・非表示：値の名前を変えて渡し、失敗を画面の理由にする', async () => {
    const rpc = vi.fn<Rpc>(() => ({}));
    const repository = createSupabaseAdminRepository(fakeClient(rpc));
    await repository.updateReportStatus('r1', { status: 'inProgress', note: null });
    await repository.hideReportedEvent('r1', {
      reasonCode: 'personalInformation',
      reasonNote: null,
    });
    expect(rpc).toHaveBeenCalledWith('admin_update_report_status', {
      p_report_id: 'r1',
      p_status: 'in_progress',
      p_note: null,
    });
    expect(rpc).toHaveBeenCalledWith('admin_hide_event', {
      p_report_id: 'r1',
      p_reason_code: 'personal_information',
      p_reason_note: null,
    });

    for (const [message, reason] of [
      ['report_not_found', 'notFound'],
      ['invalid_status', 'invalidState'],
      ['invalid_argument', 'invalid'],
    ]) {
      await expect(
        createSupabaseAdminRepository(fakeClient(fail(message ?? ''))).updateReportStatus('r1', {
          status: 'resolved',
          note: null,
        }),
      ).resolves.toEqual({ status: 'rejected', reason });
    }
    await expect(
      createSupabaseAdminRepository(fakeClient(fail('unknown'))).hideReportedEvent('r1', {
        reasonCode: 'other',
        reasonNote: null,
      }),
    ).rejects.toMatchObject({ message: 'unknown' });
  });
});

describe('createSupabaseAdminRepository：利用者', () => {
  it('検索：空の指定は呼ばずに空。見える文字がない指定も空', async () => {
    const rpc = vi.fn<Rpc>(fail('invalid_argument'));
    const repository = createSupabaseAdminRepository(fakeClient(rpc));
    await expect(repository.searchUsers('  ')).resolves.toEqual({ status: 'ok', value: [] });
    expect(rpc).not.toHaveBeenCalled();
    await expect(repository.searchUsers('​')).resolves.toEqual({ status: 'ok', value: [] });

    const found = createSupabaseAdminRepository(
      fakeClient(() => ({ data: [{ user_id: 'u1', nickname: 'そら', status: 'suspended' }] })),
    );
    await expect(found.searchUsers('そ')).resolves.toEqual({
      status: 'ok',
      value: [{ userId: 'u1', nickname: 'そら', status: 'suspended' }],
    });
  });

  it('詳細：措置の履歴と、停止で取り消すものの件数', async () => {
    const repository = createSupabaseAdminRepository(
      fakeClient(() => ({
        data: {
          user_id: 'u1',
          nickname: 'そら',
          status: 'active',
          actions: [
            {
              id: 7,
              action: 'cancel_event_by_suspension',
              reason_code: 'dating',
              reason_note: null,
              created_at: '2026-12-10T10:00:00Z',
              event_title: '練習会',
            },
          ],
          suspension_impact: {
            cancelled_participations: 1,
            retracted_applications: 2,
            cancelled_events: 3,
          },
        },
      })),
    );
    await expect(repository.getUser('u1')).resolves.toEqual({
      status: 'ok',
      value: {
        userId: 'u1',
        nickname: 'そら',
        status: 'active',
        actions: [
          {
            id: '7',
            action: 'cancelEventBySuspension',
            reasonCode: 'dating',
            reasonNote: null,
            createdAt: '2026-12-10T10:00:00Z',
            eventTitle: '練習会',
          },
        ],
        suspensionImpact: {
          cancelledParticipations: 1,
          retractedApplications: 2,
          cancelledEvents: 3,
        },
      },
    });
  });

  it('停止：理由の名前を変えて渡し、取り消した件数を返す。失敗は画面の理由にする', async () => {
    const rpc = vi.fn<Rpc>(() => ({
      data: { cancelled_participations: 0, retracted_applications: 1, cancelled_events: 0 },
    }));
    await expect(
      createSupabaseAdminRepository(fakeClient(rpc)).suspendUser('u1', {
        reasonCode: 'dangerousOrIllegal',
        reasonNote: '理由',
        reportId: 'r1',
      }),
    ).resolves.toEqual({
      status: 'done',
      impact: { cancelledParticipations: 0, retractedApplications: 1, cancelledEvents: 0 },
    });
    expect(rpc).toHaveBeenCalledWith('admin_suspend_user', {
      p_user_id: 'u1',
      p_reason_code: 'dangerous_or_illegal',
      p_reason_note: '理由',
      p_report_id: 'r1',
    });

    for (const [message, reason] of [
      ['user_not_found', 'notFound'],
      ['invalid_status', 'invalidState'],
    ]) {
      await expect(
        createSupabaseAdminRepository(fakeClient(fail(message ?? ''))).suspendUser('u1', {
          reasonCode: 'other',
          reasonNote: '理由',
          reportId: null,
        }),
      ).resolves.toEqual({ status: 'rejected', reason });
    }
  });
});
