import type { SupabaseClient } from '@supabase/supabase-js';
import { notifyViewerChange } from '../auth/supabaseAuthRepository';
import type {
  AgeGroup,
  ExperienceLevel,
  Gender,
  MyProfile,
  ProfileRepository,
  PublicProfile,
} from './types';

/** get_profiles の1行（supabase/schemas/10_auth.sql）。list_event_applicants も同じ列を返す。 */
export interface ProfileRow {
  user_id: string;
  nickname: string | null;
  experience_level: ExperienceLevel | null;
  bio: string | null;
  gender: 'male' | 'female' | 'other' | 'no_answer' | null;
  age_group: '20s' | '30s' | '40s' | '50s' | '60s_plus' | null;
  is_withdrawn: boolean;
}

// DB と画面の値の名前の違い（docs/12 の3章）
const AGE_GROUPS: Record<NonNullable<ProfileRow['age_group']>, AgeGroup> = {
  '20s': 'twenties',
  '30s': 'thirties',
  '40s': 'forties',
  '50s': 'fifties',
  '60s_plus': 'sixtiesPlus',
};
const toGender = (gender: ProfileRow['gender']): Gender | null =>
  gender === 'no_answer' ? 'noAnswer' : gender;
const toDbGender = (gender: Gender | null) => (gender === 'noAnswer' ? 'no_answer' : gender);

/** プロフィールが登録済みの行だけを画面の形にする（未登録・年代がない行は null）。 */
function toMyProfile(row: ProfileRow): MyProfile | null {
  if (row.nickname === null || row.experience_level === null || row.age_group === null) return null;
  return {
    userId: row.user_id,
    nickname: row.nickname,
    experienceLevel: row.experience_level,
    bio: row.bio,
    ageGroup: AGE_GROUPS[row.age_group],
    gender: toGender(row.gender),
  };
}

/** 本人が見られない（未ログイン・停止中・管理者）ときに DB が返すコード（03_common.sql）。 */
const NOT_READABLE = new Set(['auth_required', 'not_allowed']);

/** 他人に見せるプロフィール。退会した人は名前を出さない。プロフィールが未登録の人は null。 */
export function toPublicProfile(row: ProfileRow): PublicProfile | null {
  if (row.is_withdrawn) return { userId: row.user_id, isWithdrawn: true };
  const profile = toMyProfile(row);
  return profile ? { ...profile, isWithdrawn: false } : null;
}

export function createSupabaseProfileRepository(client: SupabaseClient): ProfileRepository {
  const fetchProfiles = async (userIds: string[]) => {
    const result = await client.rpc('get_profiles', { p_user_ids: userIds });
    if (result.error) throw result.error;
    return (result.data ?? []) as ProfileRow[];
  };
  const currentUserId = async () => {
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    return data.session?.user.id ?? null;
  };

  return {
    getProfiles: async (userIds) => {
      if (userIds.length === 0 || (await currentUserId()) === null) return [];
      // プロフィールが未登録の人は、見つからない人と同じく含めない
      return (await fetchProfiles(userIds)).flatMap((row) => toPublicProfile(row) ?? []);
    },

    getMyProfile: async () => {
      const userId = await currentUserId();
      if (userId === null) return null;
      try {
        const [row] = await fetchProfiles([userId]);
        return row ? toMyProfile(row) : null;
      } catch (error) {
        if (
          error instanceof Object &&
          'message' in error &&
          NOT_READABLE.has(String(error.message))
        )
          return null;
        throw error;
      }
    },

    saveProfile: async (input) => {
      const { error } = await client.rpc('save_profile', {
        p_nickname: input.nickname,
        p_experience_level: input.experienceLevel,
        p_bio: input.bio,
        p_gender: toDbGender(input.gender),
      });
      if (!error) {
        notifyViewerChange();
        return { status: 'saved' };
      }
      if (error.message === 'confusing_nickname' || error.message === 'invalid_profile')
        return { status: 'rejected', reason: 'invalid' };
      // 未ログイン・停止中・同意が古いなど、保存できる状態でない
      if (['auth_required', 'not_allowed', 'agreement_required'].includes(error.message))
        return { status: 'rejected', reason: 'notLoggedIn' };
      throw error;
    },
  };
}
