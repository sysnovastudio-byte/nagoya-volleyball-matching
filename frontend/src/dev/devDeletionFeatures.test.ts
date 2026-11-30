import { describe, expect, it } from 'vitest';
import { createDevApplicationRepository } from './devApplicationRepository';
import { createDevDatabase } from './devDatabase';
import { createDevNotificationRepository } from './devNotificationRepository';
import { createDevSession } from './devSession';

const NOW = new Date('2026-11-25T03:00:00Z');

function setup(userId: string | null = 'dev-user-a') {
  const db = createDevDatabase(NOW);
  const session = createDevSession(userId);
  const options = { db, session, now: () => NOW };
  return {
    db,
    session,
    applications: createDevApplicationRepository(options),
    notifications: createDevNotificationRepository(options),
  };
}

function applicationOf(db: ReturnType<typeof setup>['db'], eventId: string, userId: string) {
  const application = db.applications.find(
    (item) => item.eventId === eventId && item.userId === userId,
  );
  if (!application) throw new Error(`${eventId} の応募がありません。`);
  return application;
}

describe('通知の削除（2026-11-30 ユーザーの決定）', () => {
  it('自分の通知を削除すると返さなくなる。行は残し、重複防止の鍵も残す', async () => {
    const { db, notifications } = setup();
    const [first] = await notifications.listMine();
    if (!first) throw new Error('通知がありません。');

    expect(await notifications.deleteMine(first.id)).toEqual({ status: 'deleted' });
    expect((await notifications.listMine()).map((item) => item.id)).not.toContain(first.id);
    expect(db.notifications.find((item) => item.id === first.id)?.deletedAt).toEqual(NOW);
  });

  it('他人の通知・ない通知・削除済みの通知は、どれも notFound', async () => {
    const { db, notifications, session } = setup('dev-user-a');
    const others = db.notifications.find((item) => item.userId !== 'dev-user-a');
    if (!others) throw new Error('他人の通知がありません。');
    expect(await notifications.deleteMine(others.id)).toEqual({ status: 'notFound' });
    expect(others.deletedAt).toBeNull();
    expect(await notifications.deleteMine('unknown')).toEqual({ status: 'notFound' });

    const [mine] = await notifications.listMine();
    if (!mine) throw new Error('通知がありません。');
    await notifications.deleteMine(mine.id);
    expect(await notifications.deleteMine(mine.id)).toEqual({ status: 'notFound' });

    session.setUserId(null);
    expect(await notifications.deleteMine(mine.id)).toEqual({ status: 'notFound' });
  });
});

describe('応募一覧からの削除（2026-11-30 ユーザーの決定）', () => {
  it('キャンセルした応募は削除でき、本人の一覧から消える。主催者の応募者一覧には残る', async () => {
    const { db, applications, session } = setup();
    const cancelled = applicationOf(db, 'dev-easy-morning', 'dev-user-a');
    expect(cancelled.status).toBe('cancelled');

    expect(await applications.hideParticipation(cancelled.id)).toEqual({ status: 'done' });
    expect(
      (await applications.getMyParticipations()).map((item) => item.applicationId),
    ).not.toContain(cancelled.id);

    const hostId = db.events.find((event) => event.id === 'dev-easy-morning')?.hostId ?? null;
    session.setUserId(hostId);
    const result = await applications.listApplicants('dev-easy-morning');
    if (result.status !== 'ready') throw new Error(result.status);
    expect(result.list.applicants.map((item) => item.applicationId)).toContain(cancelled.id);
  });

  it.each([
    ['dev-weekday-night', 'pending'],
    ['dev-family-morning', 'approved'],
  ])('開催前の %s（%s）は削除できない', async (eventId, status) => {
    const { db, applications } = setup();
    const application = applicationOf(db, eventId, 'dev-user-a');
    expect(application.status).toBe(status);

    expect(await applications.hideParticipation(application.id)).toEqual({
      status: 'rejected',
      reason: 'notHideable',
    });
    expect(application.hiddenByUserAt ?? null).toBeNull();
  });

  it('却下・承認取り消しは削除できる', async () => {
    const { db, applications } = setup();
    for (const eventId of ['dev-spike-practice', 'dev-b-full']) {
      const application = applicationOf(db, eventId, 'dev-user-a');
      expect(await applications.hideParticipation(application.id)).toEqual({ status: 'done' });
    }
  });

  it('他人の応募は notFound', async () => {
    const { db, applications } = setup('dev-user-a');
    const others = db.applications.find((item) => item.userId !== 'dev-user-a');
    if (!others) throw new Error('他人の応募がありません。');
    expect(await applications.hideParticipation(others.id)).toEqual({
      status: 'rejected',
      reason: 'notFound',
    });
  });

  it('削除しても、同じ募集への応募の回数（合計3回）は減らない', async () => {
    const { db, applications } = setup();
    const cancelled = applicationOf(db, 'dev-easy-morning', 'dev-user-a');
    await applications.hideParticipation(cancelled.id);
    expect(await applications.applyToEvent('dev-easy-morning')).toEqual({ status: 'applied' });
    const rows = db.applications.filter(
      (item) => item.eventId === 'dev-easy-morning' && item.userId === 'dev-user-a',
    );
    expect(rows.map((item) => item.attemptNo)).toEqual([1, 2]);
    // 新しい応募は、本人の一覧に出る
    expect(
      (await applications.getMyParticipations()).some(
        (item) => !item.event.hidden && item.event.id === 'dev-easy-morning',
      ),
    ).toBe(true);
  });
});
