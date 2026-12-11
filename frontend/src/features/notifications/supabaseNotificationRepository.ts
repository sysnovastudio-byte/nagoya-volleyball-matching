import type { SupabaseClient } from '@supabase/supabase-js';
import type { NotificationItem, NotificationRepository, NotificationType } from './types';

/** get_my_notifications の1行（supabase/schemas/60_notifications.sql）。 */
interface NotificationRow {
  id: string;
  type: NotificationType;
  event_id: string | null;
  is_hidden: boolean;
  title: string | null;
  starts_at: string;
  ends_at: string;
  applicant_user_id: string | null;
  applicant_nickname: string | null;
  applicant_is_withdrawn: boolean | null;
  is_read: boolean;
  created_at: string;
}

/** 1回に取る件数の上限（get_my_notifications の p_limit の上限） */
const PAGE = 50;

/** 未ログイン・停止中など、自分の通知を読めない状態のコード（P0001 の message）。 */
const NOT_READABLE = new Set(['auth_required', 'not_allowed']);

const isNotReadable = (error: { code?: string; message: string }) =>
  error.code === 'P0001' && NOT_READABLE.has(error.message);

function toItem(row: NotificationRow): NotificationItem {
  return {
    id: row.id,
    type: row.type,
    // 非表示の募集は開催日時だけ（ID・タイトルは返らない）
    event:
      row.is_hidden || row.event_id === null || row.title === null
        ? { hidden: true, startsAt: row.starts_at, endsAt: row.ends_at }
        : {
            hidden: false,
            id: row.event_id,
            title: row.title,
            startsAt: row.starts_at,
            endsAt: row.ends_at,
          },
    applicant:
      row.applicant_user_id === null
        ? null
        : row.applicant_is_withdrawn || row.applicant_nickname === null
          ? { userId: row.applicant_user_id, isWithdrawn: true }
          : {
              userId: row.applicant_user_id,
              isWithdrawn: false,
              nickname: row.applicant_nickname,
            },
    createdAt: row.created_at,
    read: row.is_read,
  };
}

/** 通知の窓口の Supabase の実装。受け取る人は DB がログイン中の人に決める。 */
export function createSupabaseNotificationRepository(
  client: SupabaseClient,
): NotificationRepository {
  const signedIn = async () => {
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    return data.session !== null;
  };

  return {
    listMine: async () => {
      if (!(await signedIn())) return [];
      const items: NotificationItem[] = [];
      // 90日以内の全件を、50件ずつ読む
      for (;;) {
        const result = await client.rpc('get_my_notifications', {
          p_limit: PAGE,
          p_offset: items.length,
        });
        if (result.error) {
          if (isNotReadable(result.error)) return [];
          throw result.error;
        }
        const rows = (result.data ?? []) as NotificationRow[];
        items.push(...rows.map(toItem));
        if (rows.length < PAGE) return items;
      }
    },

    countUnread: async () => {
      if (!(await signedIn())) return 0;
      const result = await client.rpc('count_unread_notifications');
      if (result.error) {
        if (isNotReadable(result.error)) return 0;
        throw result.error;
      }
      return result.data as number;
    },

    // shortcut: DB は ID を受け取らず自分の未読をすべて既読にする。一覧を読んだ後に届いた通知も既読になる。
    // 困るようなら、ID を受け取る関数に変える
    markRead: async (notificationIds) => {
      if (notificationIds.length === 0) return;
      const { error } = await client.rpc('mark_notifications_read');
      if (error) throw error;
    },

    deleteMine: async (notificationId) => {
      const { error } = await client.rpc('delete_notification', {
        p_notification_id: notificationId,
      });
      if (!error) return { status: 'deleted' };
      // ない・他人の・削除済み、ID の形でない値は、どれも notFound
      if (
        error.code === '22P02' ||
        (error.code === 'P0001' && error.message === 'notification_not_found')
      )
        return { status: 'notFound' };
      throw error;
    },
  };
}
