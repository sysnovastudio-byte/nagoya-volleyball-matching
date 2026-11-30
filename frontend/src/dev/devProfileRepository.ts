import { ageGroupOf } from '../features/profiles/ageGroup';
import { validateProfileForm } from '../features/profiles/profileRules';
import type { MyProfile, ProfileRepository, PublicProfile } from '../features/profiles/types';
import { findDevMember, findDevUser, type DevDatabase } from './devDatabase';
import type { DevSession } from './devSession';
import type { DevUser } from './devUsers';
import { markDevModule } from './marker';

markDevModule('DEV-ONLY-DUMMY-DATA:devProfileRepository');

const MAX_PROFILES = 50;

/**
 * 生年月日から、今日の年代を計算する。生年月日そのものは返さない（2026-11-30の決定）。
 * 登録は20歳以上に限るため、計算できないのはダミーデータの誤り。
 */
function devAgeGroup(user: DevUser, now: Date) {
  const ageGroup = ageGroupOf(user.birthdate, now);
  if (!ageGroup) throw new Error(`ダミーの利用者の生年月日が正しくありません：${user.id}`);
  return ageGroup;
}

/** ログイン済みに公開する項目だけを書き出す（docs/06の4-2）。未登録の人は null。 */
export function toPublicProfile(user: DevUser, now = new Date()): PublicProfile | null {
  if (!user.profile) return null;
  return {
    userId: user.id,
    isWithdrawn: false,
    nickname: user.profile.nickname,
    experienceLevel: user.profile.experienceLevel,
    bio: user.profile.bio,
    ageGroup: devAgeGroup(user, now),
    gender: user.profile.gender,
  };
}

function toMyProfile(user: DevUser, now: Date): MyProfile | null {
  if (!user.profile) return null;
  const { nickname, experienceLevel, bio, gender } = user.profile;
  return {
    userId: user.id,
    nickname,
    experienceLevel,
    bio,
    ageGroup: devAgeGroup(user, now),
    gender,
  };
}

interface DevProfileRepositoryOptions {
  db: DevDatabase;
  session: DevSession;
  now?: () => Date;
}

/**
 * 【開発専用】プロフィールの取得。**ここでの判定は画面の確認用であり、権限の確認にはならない。**
 * 本番では get_profiles・save_profile（docs/06の6-5）がログイン済みかなどを確かめる。
 */
export function createDevProfileRepository({
  db,
  session,
  now = () => new Date(),
}: DevProfileRepositoryOptions): ProfileRepository {
  return {
    getProfiles: (userIds) => {
      if (!findDevMember(db, session.getUserId())) return Promise.resolve([]);
      const profiles = [...new Set(userIds)].slice(0, MAX_PROFILES).flatMap((userId) => {
        const user = findDevUser(db, userId);
        const profile = user && toPublicProfile(user, now());
        return profile ? [profile] : [];
      });
      return Promise.resolve(profiles);
    },
    getMyProfile: () => {
      const user = findDevMember(db, session.getUserId());
      return Promise.resolve((user && toMyProfile(user, now())) ?? null);
    },
    saveProfile: (input) => {
      const user = findDevMember(db, session.getUserId());
      if (!user) return Promise.resolve({ status: 'rejected', reason: 'notLoggedIn' });
      // 画面と同じ検証。本番では save_profile が確かめる
      const checked = validateProfileForm({ ...input, bio: input.bio ?? '' });
      if (!checked.ok) return Promise.resolve({ status: 'rejected', reason: 'invalid' });
      user.profile = { ...checked.input };
      // ログイン状態の表示（ニックネーム・プロフィールの有無）を更新する
      session.notify();
      return Promise.resolve({ status: 'saved' });
    },
  };
}
