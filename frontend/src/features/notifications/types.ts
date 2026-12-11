import type { PublicProfile } from '../profiles/types';

/**
 * 通知の種類（docs/06の4-11・14-1）。MVPでは、募集の変更（event_changed）と
 * 非表示の取り消し（event_unhidden）を作らない（M-02・M-08、2026-11-26）。
 */
export type NotificationType =
  /** 応募（NTF-01）。主催者へ */
  | 'application_received'
  /** キャンセル（NTF-02）。主催者へ */
  | 'participation_cancelled'
  /** 承認の取り消し（NTF-03）。参加者へ */
  | 'approval_revoked'
  /** 承認・却下（CND-04）。応募者へ */
  | 'application_approved'
  | 'application_rejected'
  /** 中止（NTF-04）。承認待ち・承認済みの人へ */
  | 'event_cancelled'
  /** 管理者による非表示（NTF-04）。承認待ち・承認済みの人と主催者へ */
  | 'event_hidden';

/**
 * 通知に出す応募した人。get_my_notifications はニックネームと退会したかだけを返すため、名前だけの形にする
 * （会話の相手の ConversationPartner と同じ）
 */
export type NotificationApplicant =
  | Pick<Extract<PublicProfile, { isWithdrawn: false }>, 'userId' | 'isWithdrawn' | 'nickname'>
  | Extract<PublicProfile, { isWithdrawn: true }>;

/** 通知に出す募集。非表示の募集は開催日時だけ（docs/11の4-4）。 */
export type NotificationEvent =
  | { hidden: false; id: string; title: string; startsAt: string; endsAt: string }
  | { hidden: true; startsAt: string; endsAt: string };

/**
 * 通知1件。文章は保存せず、種類と募集から画面で組み立てる（docs/06の4-11）。
 * 住所・メールアドレス・停止の理由は含めない（docs/11の3-2）。
 */
export interface NotificationItem {
  id: string;
  type: NotificationType;
  event: NotificationEvent;
  /**
   * 応募した人・キャンセルした人。主催者への通知（応募・キャンセル）だけに入れ、ほかは null。
   * 主催者は応募者一覧で同じ人を見られるため、新しく見せる情報はない
   */
  applicant: NotificationApplicant | null;
  createdAt: string;
  read: boolean;
}

/**
 * 通知の窓口。本物は get_my_notifications・count_unread_notifications・mark_notifications_read・
 * delete_notification（supabaseNotificationRepository.ts）。
 * 受け取る人は、窓口が内部でログイン状態から決める。画面から自分のIDを渡さない。
 */
export interface NotificationRepository {
  /** 自分の通知。新しい順。作成から90日を過ぎたものは返さない（DB-02）。未ログインは空を返す。 */
  listMine(): Promise<NotificationItem[]>;
  /** 自分の未読の数。主な移動に示す */
  countUnread(): Promise<number>;
  /**
   * 自分の通知を既読にする。他人の通知のIDは無視する。
   * 本物の mark_notifications_read は ID を受け取らず、自分の未読をすべて既読にする（一覧は全件を示すため、ほぼ同じ）
   */
  markRead(notificationIds: string[]): Promise<void>;
  /**
   * 自分の通知を削除する（2026-11-30 ユーザーの決定）。本番は delete_notification（docs/13の PR 7）。
   * 他人の通知・ない通知は notFound（どちらかを区別しない）
   */
  deleteMine(notificationId: string): Promise<{ status: 'deleted' } | { status: 'notFound' }>;
}
