import type { SupabaseClient } from '@supabase/supabase-js';
import type {
  ConversationRepository,
  ConversationSummary,
  Message,
  SendMessageResult,
  StartConversationResult,
} from './types';

/** get_my_conversations の1行（supabase/schemas/40_conversations.sql）。 */
interface ConversationRow {
  conversation_id: string;
  role: 'host' | 'inquirer';
  partner_id: string;
  partner_nickname: string | null;
  partner_is_withdrawn: boolean;
  event_id: string | null;
  is_hidden: boolean;
  title: string | null;
  starts_at: string;
  ends_at: string;
  last_message_at: string | null;
  sendable_until: string;
  within_send_period: boolean;
  has_unread: boolean;
}

/** messages の行（send_message の結果は sender_id がない）。 */
interface MessageRow {
  id: string;
  seq: number;
  sender_id?: string;
  body: string;
  created_at: string;
}

/** 1回に取る件数の上限（get_my_conversations の p_limit の上限、Data API の既定の最大行数） */
const CONVERSATIONS_PAGE = 50;
const MESSAGES_PAGE = 1000;

// DB の失敗のコード（P0001 の message）を、画面の断る理由に変える（docs/13 の4-1）。
// 期間・ブロック・相手の事情は、どれも cannot_send（理由を分けない。Q-20）。表にないコードは例外

/** ログインし直せば直る（未ログイン・停止中・同意が古い）もの。 */
const SESSION_CODES = ['auth_required', 'not_allowed', 'agreement_required'];

type StartRejection = Extract<StartConversationResult, { status: 'rejected' }>['reason'];
type SendRejection = Extract<SendMessageResult, { status: 'rejected' }>['reason'];

const START_REJECTIONS: Record<string, StartRejection> = {
  ...Object.fromEntries(SESSION_CODES.map((code) => [code, 'notLoggedIn' as const])),
  profile_required: 'profileRequired',
  cannot_send: 'notAllowed',
  // ID の形でない値は、ない募集・応募と同じにする
  '22P02': 'notAllowed',
  rate_limited: 'rateLimited',
};

const SEND_REJECTIONS: Record<string, SendRejection> = {
  ...Object.fromEntries(SESSION_CODES.map((code) => [code, 'notLoggedIn' as const])),
  profile_required: 'profileRequired',
  cannot_send: 'notAllowed',
  '22P02': 'notAllowed',
  rate_limited: 'rateLimited',
  invalid_body: 'invalid',
};

/** 関数の失敗（P0001）の message。ID の形でない値は 22P02。 */
function codeOf(error: { code?: string; message: string }) {
  if (error.code === '22P02') return '22P02';
  return error.code === 'P0001' ? error.message : '';
}

const isInvalidId = (error: unknown) =>
  error instanceof Object && 'code' in error && error.code === '22P02';

function toSummary(row: ConversationRow): ConversationSummary {
  return {
    id: row.conversation_id,
    role: row.role,
    // プロフィールがない人（ふつうはいない）は、退会した人と同じに示す
    partner:
      row.partner_is_withdrawn || row.partner_nickname === null
        ? { userId: row.partner_id, isWithdrawn: true }
        : { userId: row.partner_id, isWithdrawn: false, nickname: row.partner_nickname },
    // 非表示の募集は開催日時だけ（docs/11 の3-1）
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
    lastMessageAt: row.last_message_at,
    withinSendPeriod: row.within_send_period,
    sendableUntil: row.sendable_until,
    hasUnread: row.has_unread,
  };
}

const toMessage = (row: MessageRow, isMine: boolean): Message => ({
  id: row.id,
  seq: Number(row.seq),
  isMine,
  body: row.body,
  createdAt: row.created_at,
});

export function createSupabaseConversationRepository(
  client: SupabaseClient,
): ConversationRepository {
  const myUserId = async () => {
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    return data.session?.user.id ?? null;
  };

  const start = async (args: Record<string, unknown>): Promise<StartConversationResult> => {
    const result = await client.rpc('start_conversation', args);
    if (!result.error) return { status: 'opened', conversationId: result.data as string };
    const reason = START_REJECTIONS[codeOf(result.error)];
    if (reason) return { status: 'rejected', reason };
    throw result.error;
  };

  return {
    startConversation: (eventId) => start({ p_event_id: eventId }),

    startConversationWithApplicant: (applicationId) => start({ p_participant_id: applicationId }),

    listMine: async () => {
      if (!(await myUserId())) return [];
      const rows: ConversationRow[] = [];
      for (;;) {
        const result = await client.rpc('get_my_conversations', {
          p_limit: CONVERSATIONS_PAGE,
          p_offset: rows.length,
        });
        if (result.error) throw result.error;
        const page = result.data as ConversationRow[];
        rows.push(...page);
        if (page.length < CONVERSATIONS_PAGE) return rows.map(toSummary);
      }
    },

    getMessages: async (conversationId) => {
      const userId = await myUserId();
      if (!userId) return null;
      const head = await client.rpc('get_my_conversations', { p_conversation_id: conversationId });
      if (head.error) {
        if (isInvalidId(head.error)) return null;
        throw head.error;
      }
      const row = (head.data as ConversationRow[])[0];
      if (!row) return null;

      // 送信者の ID は、自分の送信かを決めるためだけに使い、画面には渡さない
      const messages: Message[] = [];
      for (;;) {
        const { data, error } = await client
          .from('messages')
          .select('id, seq, sender_id, body, created_at')
          .eq('conversation_id', conversationId)
          .order('seq')
          .range(messages.length, messages.length + MESSAGES_PAGE - 1);
        if (error) throw error;
        const page = data as MessageRow[];
        messages.push(...page.map((message) => toMessage(message, message.sender_id === userId)));
        if (page.length < MESSAGES_PAGE) break;
      }
      return { conversation: toSummary(row), messages };
    },

    send: async ({ conversationId, body, clientRequestId }) => {
      const result = await client.rpc('send_message', {
        p_conversation_id: conversationId,
        p_body: body,
        p_client_request_id: clientRequestId,
      });
      if (result.error) {
        const reason = SEND_REJECTIONS[codeOf(result.error)];
        if (reason) return { status: 'rejected', reason };
        throw result.error;
      }
      const row = (result.data as MessageRow[] | null)?.[0];
      if (!row) throw new Error('送信の結果がありません。');
      return { status: 'sent', message: toMessage(row, true) };
    },

    markRead: async (conversationId, seq) => {
      const { error } = await client.rpc('mark_conversation_read', {
        p_conversation_id: conversationId,
        p_seq: seq,
      });
      if (error) throw error;
    },
  };
}
