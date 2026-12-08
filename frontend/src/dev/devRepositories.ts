import { authRepository } from '../features/auth/repository';
import type { Viewer } from '../features/auth/types';
import { createDevAccountRepository } from './devAccountRepository';
import { createDevAdminRepository } from './devAdminRepository';
import { createDevConversationRepository } from './devConversationRepository';
import { createDevApplicationRepository } from './devApplicationRepository';
import { createDevAuthRepository, DEV_SIGN_IN_USER_ID } from './devAuthRepository';
import { createDevBlockRepository } from './devBlockRepository';
import { createDevDatabase } from './devDatabase';
import { createDevEventRepository } from './devEventRepository';
import { createDevNotificationRepository } from './devNotificationRepository';
import { createDevProfileRepository } from './devProfileRepository';
import { createDevReportRepository } from './devReportRepository';
import { createDevSession } from './devSession';
import { DEV_ADMIN_ID } from './devUsers';
import { DEV_DATA_MARKER, markDevModule } from './marker';

markDevModule('DEV-ONLY-DUMMY-DATA:devRepositories');

/**
 * 【開発専用】画面が使う開発用の窓口。すべて同じデータとログイン状態を共有する。
 * 各機能の repository.ts が、開発時にだけ動的に読み込む。
 */
console.info(`[${DEV_DATA_MARKER}] 開発用のダミーデータを使っています。`);

export const devSession = createDevSession();
export const devDatabase = createDevDatabase(new Date());

export const devAuthRepository = createDevAuthRepository({
  db: devDatabase,
  session: devSession,
});
export const devEventRepository = createDevEventRepository({
  db: devDatabase,
  session: devSession,
});
export const devApplicationRepository = createDevApplicationRepository({
  db: devDatabase,
  session: devSession,
});
export const devProfileRepository = createDevProfileRepository({
  db: devDatabase,
  session: devSession,
});
export const devConversationRepository = createDevConversationRepository({
  db: devDatabase,
  session: devSession,
});
export const devNotificationRepository = createDevNotificationRepository({
  db: devDatabase,
  session: devSession,
});
export const devBlockRepository = createDevBlockRepository({
  db: devDatabase,
  session: devSession,
});
export const devReportRepository = createDevReportRepository({
  db: devDatabase,
  session: devSession,
});
export const devAccountRepository = createDevAccountRepository({
  db: devDatabase,
  session: devSession,
});
export const devAdminRepository = createDevAdminRepository({
  db: devDatabase,
  session: devSession,
});

/**
 * 本物（Supabase）につないでいるとき（VITE_USE_DEV_DATA が true でない）。
 * まだ差し替えていない窓口（通知・ブロックなど）だけがダミーを使い、ログイン状態は本物に合わせる。
 * 開発用の帯では利用者を切り替えない。
 */
export const followsRealAuth = import.meta.env.VITE_USE_DEV_DATA !== 'true';

/** 本物のログイン状態に近いダミーの利用者。shortcut: 種類（一般・未登録・停止・管理者）だけ合わせる。全部を差し替えたら消す */
function devUserFor(viewer: Viewer | null) {
  if (!viewer) return null;
  if (viewer.role === 'admin') return DEV_ADMIN_ID;
  if (viewer.status === 'suspended') return 'dev-user-suspended';
  return viewer.profile ? DEV_SIGN_IN_USER_ID : 'dev-user-no-profile';
}

if (followsRealAuth) {
  const sync = () => {
    authRepository.getViewer().then(
      (viewer) => {
        devSession.setUserId(devUserFor(viewer));
      },
      () => {
        devSession.setUserId(null);
      },
    );
  };
  sync();
  authRepository.onViewerChange(sync);
}
