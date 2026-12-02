SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.assert_counterpart_available (
  p_self  uuid,
  p_other uuid
)
  RETURNS void
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if not private.is_counterpart_available(p_self, p_other) then
    raise exception using errcode = 'P0001', message = 'counterpart_unavailable';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION private.check_message_sender()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if not exists (
    select 1 from public.conversations as c
    where c.id = new.conversation_id and new.sender_id in (c.host_id, c.inquirer_id)
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_sender';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.get_my_conversations (
  p_conversation_id uuid,
  p_limit           integer,
  p_offset          integer
)
  RETURNS TABLE (
    conversation_id      uuid,
    role                 text,
    partner_id           uuid,
    partner_nickname     text,
    partner_is_withdrawn boolean,
    event_id             uuid,
    is_hidden            boolean,
    title                text,
    starts_at            timestamp with time zone,
    ends_at              timestamp with time zone,
    last_message_at      timestamp with time zone,
    sendable_until       timestamp with time zone,
    within_send_period   boolean,
    has_unread           boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION private.is_conversation_party (
  p_conversation_id uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1 from public.conversations as c
    where c.id = p_conversation_id and (select auth.uid()) in (c.host_id, c.inquirer_id)
  );
$function$;

CREATE OR REPLACE FUNCTION private.is_counterpart_available (
  p_self  uuid,
  p_other uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1 from public.users as u
    where u.id = p_other and u.status = 'active' and u.role = 'user'
  );
$function$;

CREATE OR REPLACE FUNCTION private.mark_conversation_read (
  p_conversation_id uuid,
  p_seq             bigint
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION private.rate_limit_of (
  p_action text
)
  RETURNS integer
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case p_action
    when 'create_event' then 5
    when 'apply_to_event' then 20
    when 'start_conversation' then 10
    when 'send_message_minute' then 10
    when 'send_message_hour' then 60
  end;
$function$;

CREATE OR REPLACE FUNCTION private.send_message (
  p_conversation_id   uuid,
  p_body              text,
  p_client_request_id uuid
)
  RETURNS TABLE (
    id         uuid,
    seq        bigint,
    body       text,
    created_at timestamp with time zone
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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
  v_now := clock_timestamp();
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
$function$;

CREATE OR REPLACE FUNCTION private.send_period_end (
  p_ends_at timestamp with time zone
)
  RETURNS timestamp WITH time zone
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select p_ends_at + interval '7 days';
$function$;

CREATE OR REPLACE FUNCTION private.start_conversation (
  p_event_id       uuid,
  p_participant_id uuid
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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

  v_now := clock_timestamp();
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
$function$;

CREATE OR REPLACE FUNCTION public.get_my_conversations (
  p_conversation_id uuid    DEFAULT NULL::uuid,
  p_limit           integer DEFAULT 50,
  p_offset          integer DEFAULT 0
)
  RETURNS TABLE (
    conversation_id      uuid,
    role                 text,
    partner_id           uuid,
    partner_nickname     text,
    partner_is_withdrawn boolean,
    event_id             uuid,
    is_hidden            boolean,
    title                text,
    starts_at            timestamp with time zone,
    ends_at              timestamp with time zone,
    last_message_at      timestamp with time zone,
    sendable_until       timestamp with time zone,
    within_send_period   boolean,
    has_unread           boolean
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.get_my_conversations(p_conversation_id, p_limit, p_offset);
$function$;

REVOKE ALL ON FUNCTION "public"."get_my_conversations"(uuid, integer, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.mark_conversation_read (
  p_conversation_id uuid,
  p_seq             bigint
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.mark_conversation_read(p_conversation_id, p_seq);
$function$;

REVOKE ALL ON FUNCTION "public"."mark_conversation_read"(uuid, bigint) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.send_message (
  p_conversation_id   uuid,
  p_body              text,
  p_client_request_id uuid
)
  RETURNS TABLE (
    id         uuid,
    seq        bigint,
    body       text,
    created_at timestamp with time zone
  )
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select * from private.send_message(p_conversation_id, p_body, p_client_request_id);
$function$;

REVOKE ALL ON FUNCTION "public"."send_message"(uuid, text, uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.start_conversation (
  p_event_id       uuid DEFAULT NULL::uuid,
  p_participant_id uuid DEFAULT NULL::uuid
)
  RETURNS uuid
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.start_conversation(p_event_id, p_participant_id);
$function$;

REVOKE ALL ON FUNCTION "public"."start_conversation"(uuid, uuid) FROM PUBLIC, "anon", "service_role";

CREATE TRIGGER conversations_immutable
  BEFORE UPDATE ON public.conversations
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('id', 'event_id', 'host_id', 'inquirer_id', 'started_by', 'created_at');

CREATE TRIGGER messages_no_update
  BEFORE UPDATE ON public.messages
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_update();

CREATE TRIGGER messages_sender_check
  BEFORE INSERT ON public.messages
  FOR EACH ROW
  EXECUTE FUNCTION private.check_message_sender();

CREATE POLICY "conversations_select_party" ON "public"."conversations"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.is_active_user() AS is_active_user) AND ((( SELECT auth.uid() AS uid) = host_id) OR (( SELECT auth.uid() AS uid) = inquirer_id))));

CREATE POLICY "messages_select_party" ON "public"."messages"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.is_active_user() AS is_active_user) AND private.is_conversation_party(conversation_id)));

REVOKE ALL ON FUNCTION "private"."check_message_sender"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."get_my_conversations"(uuid, integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_my_conversations"(uuid, integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."is_conversation_party"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."is_conversation_party"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."is_counterpart_available"(uuid, uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."mark_conversation_read"(uuid, bigint) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."mark_conversation_read"(uuid, bigint) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."send_message"(uuid, text, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."send_message"(uuid, text, uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."send_period_end"(timestamp WITH time zone) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."start_conversation"(uuid, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."start_conversation"(uuid, uuid) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."get_my_conversations"(uuid, integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."get_my_conversations"(uuid, integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_conversations"(uuid, integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."mark_conversation_read"(uuid, bigint) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."mark_conversation_read"(uuid, bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."mark_conversation_read"(uuid, bigint) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."send_message"(uuid, text, uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."send_message"(uuid, text, uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."send_message"(uuid, text, uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."start_conversation"(uuid, uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."start_conversation"(uuid, uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."start_conversation"(uuid, uuid) TO "postgres";

REVOKE ALL ("created_at") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("created_at") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("event_id") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("event_id") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("host_id") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("host_id") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("id") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("id") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("inquirer_id") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("inquirer_id") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("last_message_at") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("last_message_at") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("started_by") ON TABLE "public"."conversations" FROM "authenticated";

GRANT SELECT ("started_by") ON TABLE "public"."conversations" TO "authenticated";

REVOKE ALL ("body") ON TABLE "public"."messages" FROM "authenticated";

GRANT SELECT ("body") ON TABLE "public"."messages" TO "authenticated";

REVOKE ALL ("conversation_id") ON TABLE "public"."messages" FROM "authenticated";

GRANT SELECT ("conversation_id") ON TABLE "public"."messages" TO "authenticated";

REVOKE ALL ("created_at") ON TABLE "public"."messages" FROM "authenticated";

GRANT SELECT ("created_at") ON TABLE "public"."messages" TO "authenticated";

REVOKE ALL ("id") ON TABLE "public"."messages" FROM "authenticated";

GRANT SELECT ("id") ON TABLE "public"."messages" TO "authenticated";

REVOKE ALL ("sender_id") ON TABLE "public"."messages" FROM "authenticated";

GRANT SELECT ("sender_id") ON TABLE "public"."messages" TO "authenticated";

REVOKE ALL ("seq") ON TABLE "public"."messages" FROM "authenticated";

GRANT SELECT ("seq") ON TABLE "public"."messages" TO "authenticated";
