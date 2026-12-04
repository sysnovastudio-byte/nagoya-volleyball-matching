-- =====================================================================
-- 40_conversations.sql：会話（conversations）・メッセージ（messages）の関数・ポリシー・トリガー
-- （docs/13 の PR 5、docs/06 の4-7・4-8・5-0・5-3・5-6・5-7・6-4・6-5・14-4）
--
-- - 入口は public（SECURITY INVOKER）、処理本体と判定は private（SECURITY DEFINER）。docs/13 の2-4 の B
-- - 決定済みのルール：会話は募集ごと・問い合わせた人ごとに1つ（Q-21）／送信できるのは開催の終了から7日後まで
--   （中止も予定の終了から）／1,000文字まで／編集・削除なし／回数の上限（送信 1分10通・1時間60通、
--   会話の開始 1日10件。Q-10）／メッセージのない会話は、会話一覧では始めた人だけに見せる（DB-29）
-- - 期間・相手の事情・当事者でない・非表示などの拒否は、どれも cannot_send（「送信できません」。Q-20）。
--   回数の上限だけは rate_limited（相手の事情より先に判定するため、ブロックを推測させない。5-7）
-- - ロックの順（5-0）：回数の勧告的ロック → users（両者、ID の小さい順、FOR SHARE）→ events（FOR SHARE）
--   → conversations。相手の ID は、変わらない列からロックの前に求める
-- - 時刻はロックの後の private.clock_now() で比べる（5-0）
-- - ブロック（PR 6）は private.is_counterpart_available（03_common.sql）で判定する。
--   メッセージの通知は、通知の種類（docs/12 の SCR-012）にないため作らない
-- - Realtime は使わない（M-07）
-- =====================================================================


-- 送信できる期間の終わり（開催の終了日時の7日後。中止も予定の終了から。11の3-1）
create function private.send_period_end(p_ends_at timestamptz)
  returns timestamptz
  language sql
  stable
  set search_path = ''
as $$
  select p_ends_at + interval '7 days';
$$;

revoke all on function private.send_period_end(timestamptz) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- トリガー（4-7・4-8）
-- 送信者が会話の当事者であることを、追加のときにも確かめる（運営者の手作業や関数の誤りへの備え）。
-- メッセージは編集・削除しない（Q-21）。会話の当事者・募集・始めた人は変えない
-- ---------------------------------------------------------------------
create function private.check_message_sender()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  if not exists (
    select 1 from public.conversations as c
    where c.id = new.conversation_id and new.sender_id in (c.host_id, c.inquirer_id)
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_sender';
  end if;
  return new;
end;
$$;

revoke all on function private.check_message_sender() from public, anon, authenticated, service_role;

create trigger messages_sender_check
  before insert on public.messages
  for each row execute function private.check_message_sender();

create trigger messages_no_update
  before update on public.messages
  for each row execute function private.forbid_update();

create trigger conversations_immutable
  before update on public.conversations
  for each row execute function private.forbid_immutable_columns(
    'id', 'event_id', 'host_id', 'inquirer_id', 'started_by', 'created_at'
  );


-- ---------------------------------------------------------------------
-- RLS（06の6-4、5-7）：当事者で、利用中（active）の人だけ。
-- 列：既読の位置（*_last_read_seq）と client_request_id は SELECT の権限を与えない（02_grants.sql）
-- ---------------------------------------------------------------------

-- 自分がその会話の当事者か（messages の RLS）
create function private.is_conversation_party(p_conversation_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select exists (
    select 1 from public.conversations as c
    where c.id = p_conversation_id and (select auth.uid()) in (c.host_id, c.inquirer_id)
  );
$$;

revoke all on function private.is_conversation_party(uuid) from public, anon, authenticated, service_role;
grant execute on function private.is_conversation_party(uuid) to authenticated;

create policy conversations_select_party
  on public.conversations
  for select
  to authenticated
  using (
    (select private.is_active_user())
    and (select auth.uid()) in (host_id, inquirer_id)
  );

create policy messages_select_party
  on public.messages
  for select
  to authenticated
  using (
    (select private.is_active_user())
    and private.is_conversation_party(conversation_id)
  );


-- ---------------------------------------------------------------------
-- start_conversation（06の6-5、DB-10・SD-10）：会話を始める。会話の ID を返す
-- 引数は、問い合わせる人は募集の ID（p_event_id）、主催者は申請の ID（p_participant_id）。どちらか1つ。
-- 1. 閲覧用の共通の検証の後、すでにある会話は、回数・期限・相手の事情を判定する前に返す（5-0 の再送）
-- 2. 回数の勧告的ロック → users（両者）→ 共通の検証 → events（FOR SHARE）。待つ間にできた会話も返す
-- 3. 非表示の募集は始められない。期限（DB-10）：
--    問い合わせる人：承認済みなら送信できる期間内、それ以外（申請前の質問）は開催開始前で中止でない。
--    主催者：相手の申請が承認待ち・承認済みで、送信できる期間内
-- 4. 直近24時間に始めた会話が上限（10件）なら rate_limited
-- 5. 相手の事情（停止・退会・双方向のブロック）。3・5 と、ない・自分の募集・他人の申請は、どれも cannot_send
-- 6. 主催者と問い合わせた人が同時に始めても、一意制約で1つにまとめる
-- ---------------------------------------------------------------------
create function private.start_conversation(p_event_id uuid, p_participant_id uuid)
  returns uuid
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := private.require_user_read();
  v_event_id uuid;
  v_host uuid;
  v_inquirer uuid;
  v_event public.events;
  v_now timestamptz;
  v_id uuid;
begin
  if (p_event_id is null) = (p_participant_id is null) then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  -- 相手と募集を、変わらない列からロックの前に求める
  if p_participant_id is not null then
    select ep.event_id, ep.host_id, ep.user_id into v_event_id, v_host, v_inquirer
    from public.event_participants as ep
    where ep.id = p_participant_id;
    if not found or v_host <> v_uid then
      raise exception using errcode = 'P0001', message = 'cannot_send';
    end if;
  else
    select e.id, e.host_id into v_event_id, v_host
    from public.events as e
    where e.id = p_event_id;
    if not found or v_host = v_uid then
      raise exception using errcode = 'P0001', message = 'cannot_send';
    end if;
    v_inquirer := v_uid;
  end if;

  select c.id into v_id
  from public.conversations as c
  where c.event_id = v_event_id and c.inquirer_id = v_inquirer;
  if found then
    return v_id;
  end if;

  perform private.lock_rate_limit('start_conversation', v_uid);

  perform 1 from public.users as u
  where u.id in (v_host, v_inquirer)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = v_event_id
  for share;

  -- ロックを待つ間に、同じ会話ができていればそれを返す
  select c.id into v_id
  from public.conversations as c
  where c.event_id = v_event_id and c.inquirer_id = v_inquirer;
  if found then
    return v_id;
  end if;

  v_now := private.clock_now();
  if v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'cannot_send';
  end if;
  if p_participant_id is not null then
    if not exists (
      select 1 from public.event_participants as ep
      where ep.id = p_participant_id and ep.status in ('pending', 'approved')
    ) or v_now > private.send_period_end(v_event.ends_at) then
      raise exception using errcode = 'P0001', message = 'cannot_send';
    end if;
  elsif exists (
    select 1 from public.event_participants as ep
    where ep.event_id = v_event_id and ep.user_id = v_uid and ep.status = 'approved'
  ) then
    if v_now > private.send_period_end(v_event.ends_at) then
      raise exception using errcode = 'P0001', message = 'cannot_send';
    end if;
  elsif v_event.status = 'cancelled' or v_now >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'cannot_send';
  end if;

  if (
    select count(*) from public.conversations as c
    where c.started_by = v_uid and c.created_at > v_now - interval '24 hours'
  ) >= private.rate_limit_of('start_conversation') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  if not private.is_counterpart_available(v_uid, case when v_uid = v_host then v_inquirer else v_host end) then
    raise exception using errcode = 'P0001', message = 'cannot_send';
  end if;

  insert into public.conversations (event_id, host_id, inquirer_id, started_by)
  values (v_event_id, v_host, v_inquirer, v_uid)
  on conflict on constraint conversations_event_inquirer_unique do nothing
  returning id into v_id;
  if v_id is null then
    -- 相手が同時に始めた会話（確定を待った後の新しい文で読む）
    select c.id into v_id
    from public.conversations as c
    where c.event_id = v_event_id and c.inquirer_id = v_inquirer;
  end if;
  return v_id;
end;
$$;

revoke all on function private.start_conversation(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function private.start_conversation(uuid, uuid) to authenticated;

create function public.start_conversation(p_event_id uuid default null, p_participant_id uuid default null)
  returns uuid
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.start_conversation(p_event_id, p_participant_id);
$$;

revoke all on function public.start_conversation(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.start_conversation(uuid, uuid) to authenticated;


-- ---------------------------------------------------------------------
-- send_message（06の5-7、5-6）：当事者。送信者は常に auth.uid()（引数で受け取らない）
-- 1. 会話の当事者でなければ cannot_send。相手は会話の列から求める
-- 2. 送信者の勧告的ロック → 同じ client_request_id があれば、回数に数えずにそれを返す
-- 3. users（両者、FOR SHARE）→ 共通の検証 → 送信できる期間（ロックの後の private.clock_now()）
-- 4. ロックの後に直近の送信数を数える（1分10通・1時間60通）→ rate_limited
-- 5. 相手の事情（停止・退会・双方向のブロック）→ cannot_send
-- 6. 会話の行をロックしてから追加し（seq と created_at の順を会話の中でそろえる）、last_message_at を更新する
-- 本文は空白だけ・1,000文字を超えると invalid_body（01・03 の CHECK）
-- ---------------------------------------------------------------------
create function private.send_message(p_conversation_id uuid, p_body text, p_client_request_id uuid)
  returns table (id uuid, seq bigint, body text, created_at timestamptz)
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_ends_at timestamptz;
  v_now timestamptz;
  v_msg public.messages;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if p_client_request_id is null then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into v_conv from public.conversations as c where c.id = p_conversation_id;
  if not found or v_uid not in (v_conv.host_id, v_conv.inquirer_id) then
    raise exception using errcode = 'P0001', message = 'cannot_send';
  end if;

  perform private.lock_rate_limit('send_message', v_uid);

  select * into v_msg
  from public.messages as m
  where m.sender_id = v_uid and m.client_request_id = p_client_request_id;
  if found then
    if v_msg.conversation_id <> v_conv.id then
      raise exception using errcode = 'P0001', message = 'invalid_argument';
    end if;
    return query select v_msg.id, v_msg.seq, v_msg.body, v_msg.created_at;
    return;
  end if;

  perform 1 from public.users as u
  where u.id in (v_conv.host_id, v_conv.inquirer_id)
  order by u.id
  for share;
  perform private.require_member(true);

  select e.ends_at into v_ends_at from public.events as e where e.id = v_conv.event_id;
  v_now := private.clock_now();
  if v_now > private.send_period_end(v_ends_at) then
    raise exception using errcode = 'P0001', message = 'cannot_send';
  end if;

  if (
    select count(*) from public.messages as m
    where m.sender_id = v_uid and m.created_at > v_now - interval '1 minute'
  ) >= private.rate_limit_of('send_message_minute')
  or (
    select count(*) from public.messages as m
    where m.sender_id = v_uid and m.created_at > v_now - interval '1 hour'
  ) >= private.rate_limit_of('send_message_hour') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  if not private.is_counterpart_available(
    v_uid, case when v_uid = v_conv.host_id then v_conv.inquirer_id else v_conv.host_id end
  ) then
    raise exception using errcode = 'P0001', message = 'cannot_send';
  end if;

  perform 1 from public.conversations as c where c.id = v_conv.id for no key update;

  begin
    insert into public.messages (conversation_id, sender_id, body, client_request_id)
    values (v_conv.id, v_uid, p_body, p_client_request_id)
    returning * into v_msg;
  exception
    when check_violation or not_null_violation then
      raise exception using errcode = 'P0001', message = 'invalid_body';
  end;

  update public.conversations set last_message_at = v_msg.created_at where id = v_conv.id;

  return query select v_msg.id, v_msg.seq, v_msg.body, v_msg.created_at;
end;
$$;

revoke all on function private.send_message(uuid, text, uuid) from public, anon, authenticated, service_role;
grant execute on function private.send_message(uuid, text, uuid) to authenticated;

create function public.send_message(p_conversation_id uuid, p_body text, p_client_request_id uuid)
  returns table (id uuid, seq bigint, body text, created_at timestamptz)
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select * from private.send_message(p_conversation_id, p_body, p_client_request_id);
$$;

revoke all on function public.send_message(uuid, text, uuid) from public, anon, authenticated, service_role;
grant execute on function public.send_message(uuid, text, uuid) to authenticated;


-- ---------------------------------------------------------------------
-- mark_conversation_read（06の14-4、M-09）：当事者。自分の側の既読の位置だけを変える。
-- 値は小さくならず、その会話にある seq を超えない。当事者でなければ何もしない
-- ---------------------------------------------------------------------
create function private.mark_conversation_read(p_conversation_id uuid, p_seq bigint)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := private.require_user_read();
  v_seq bigint;
begin
  if p_seq is null then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select least(p_seq, coalesce(max(m.seq), 0)) into v_seq
  from public.messages as m
  where m.conversation_id = p_conversation_id;

  update public.conversations as c
  set
    host_last_read_seq = case when c.host_id = v_uid then greatest(c.host_last_read_seq, v_seq)
      else c.host_last_read_seq end,
    inquirer_last_read_seq = case when c.inquirer_id = v_uid then greatest(c.inquirer_last_read_seq, v_seq)
      else c.inquirer_last_read_seq end
  where c.id = p_conversation_id and v_uid in (c.host_id, c.inquirer_id);
end;
$$;

revoke all on function private.mark_conversation_read(uuid, bigint) from public, anon, authenticated, service_role;
grant execute on function private.mark_conversation_read(uuid, bigint) to authenticated;

create function public.mark_conversation_read(p_conversation_id uuid, p_seq bigint)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.mark_conversation_read(p_conversation_id, p_seq);
$$;

revoke all on function public.mark_conversation_read(uuid, bigint) from public, anon, authenticated, service_role;
grant execute on function public.mark_conversation_read(uuid, bigint) to authenticated;


-- ---------------------------------------------------------------------
-- get_my_conversations（06の6-5、SD-02・SD-09）：当事者。1回50件まで、新しく動いた順
-- p_conversation_id を指定すると、その会話だけを返す（自分が当事者でなければ空）。
-- 一覧（指定なし）では、メッセージのない会話は始めた人だけに返す（DB-29）。
-- 相手の既読は返さず、自分の「未読あり」だけを返す（14-4）。非表示の募集は開催日時だけ（5-12）
-- ---------------------------------------------------------------------
create function private.get_my_conversations(p_conversation_id uuid, p_limit integer, p_offset integer)
  returns table (
    conversation_id uuid,
    role text,
    partner_id uuid,
    partner_nickname text,
    partner_is_withdrawn boolean,
    event_id uuid,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    last_message_at timestamptz,
    sendable_until timestamptz,
    within_send_period boolean,
    has_unread boolean
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_uid uuid := private.require_user_read();
  v_now timestamptz := now();
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;

  return query
    select
      c.id,
      case when c.host_id = v_uid then 'host' else 'inquirer' end,
      pu.id,
      p.nickname,
      pu.status in ('withdrawing', 'withdrawn'),
      case when e.hidden_at is null then e.id end,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      c.last_message_at,
      private.send_period_end(e.ends_at),
      v_now <= private.send_period_end(e.ends_at),
      exists (
        select 1 from public.messages as m
        where m.conversation_id = c.id
          and m.sender_id <> v_uid
          and m.seq > case when c.host_id = v_uid then c.host_last_read_seq else c.inquirer_last_read_seq end
      )
    from public.conversations as c
    join public.events as e on e.id = c.event_id
    join public.users as pu on pu.id = case when c.host_id = v_uid then c.inquirer_id else c.host_id end
    left join public.profiles as p on p.user_id = pu.id
    where v_uid in (c.host_id, c.inquirer_id)
      and (
        (p_conversation_id is not null and c.id = p_conversation_id)
        or (p_conversation_id is null and (c.last_message_at is not null or c.started_by = v_uid))
      )
    order by coalesce(c.last_message_at, c.created_at) desc, c.id
    limit p_limit
    offset p_offset;
end;
$$;

revoke all on function private.get_my_conversations(uuid, integer, integer) from public, anon, authenticated, service_role;
grant execute on function private.get_my_conversations(uuid, integer, integer) to authenticated;

create function public.get_my_conversations(
  p_conversation_id uuid default null,
  p_limit integer default 50,
  p_offset integer default 0
)
  returns table (
    conversation_id uuid,
    role text,
    partner_id uuid,
    partner_nickname text,
    partner_is_withdrawn boolean,
    event_id uuid,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    last_message_at timestamptz,
    sendable_until timestamptz,
    within_send_period boolean,
    has_unread boolean
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.get_my_conversations(p_conversation_id, p_limit, p_offset);
$$;

revoke all on function public.get_my_conversations(uuid, integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.get_my_conversations(uuid, integer, integer) to authenticated;
