SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.cancel_event (
  p_event_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_event public.events;
  v_now timestamptz;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  perform 1 from public.users as u where u.id = v_uid for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = p_event_id and e.host_id = v_uid
  for no key update;
  if not found or v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'event_not_found';
  end if;

  v_now := clock_timestamp();
  if v_event.status = 'cancelled' or v_now >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'not_cancellable';
  end if;

  update public.events
  set status = 'cancelled', cancelled_at = v_now
  where id = v_event.id;

  perform private.notify_event(v_event.id, 'cancelled', null);
end;
$function$;

CREATE OR REPLACE FUNCTION private.count_unread_notifications()
  RETURNS integer
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select count(*)::integer
  from public.notifications as n
  where n.user_id = private.require_user_read()
    and n.read_at is null
    and n.deleted_at is null
    and n.created_at > now() - interval '90 days';
$function$;

CREATE OR REPLACE FUNCTION private.create_notification (
  p_user_id        uuid,
  p_type           text,
  p_event_id       uuid,
  p_participant_id uuid,
  p_dedupe_key     text
)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  insert into public.notifications (user_id, type, event_id, participant_id, dedupe_key)
  select p_user_id, p_type, p_event_id, p_participant_id, p_dedupe_key
  from public.users as u
  where u.id = p_user_id and u.status not in ('withdrawing', 'withdrawn')
  on conflict on constraint notifications_dedupe_unique do nothing;
$function$;

CREATE OR REPLACE FUNCTION private.delete_notification (
  p_notification_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := private.require_user_read();
begin
  update public.notifications as n
  set deleted_at = now()
  where n.id = p_notification_id and n.user_id = v_uid and n.deleted_at is null;
  if not found then
    raise exception using errcode = 'P0001', message = 'notification_not_found';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION private.get_my_notifications (
  p_limit  integer,
  p_offset integer
)
  RETURNS TABLE (
    id                     uuid,
    type                   text,
    event_id               uuid,
    is_hidden              boolean,
    title                  text,
    starts_at              timestamp with time zone,
    ends_at                timestamp with time zone,
    participant_id         uuid,
    applicant_user_id      uuid,
    applicant_nickname     text,
    applicant_age_group    text,
    applicant_is_withdrawn boolean,
    is_read                boolean,
    created_at             timestamp with time zone
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
#variable_conflict use_column
declare
  v_uid uuid := private.require_user_read();
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;

  return query
    select
      n.id,
      n.type,
      case when e.hidden_at is null then e.id end,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      case when e.hidden_at is null then n.participant_id end,
      au.id,
      p.nickname,
      private.age_group_of(b.birthdate),
      au.status in ('withdrawing', 'withdrawn'),
      n.read_at is not null,
      n.created_at
    from public.notifications as n
    join public.events as e on e.id = n.event_id
    left join public.event_participants as ep on ep.id = n.participant_id
    left join public.users as au on au.id = ep.user_id and ep.user_id <> v_uid and e.hidden_at is null
    left join public.profiles as p on p.user_id = au.id
    left join private.user_birthdates as b on b.user_id = au.id
    where n.user_id = v_uid
      and n.deleted_at is null
      and n.created_at > now() - interval '90 days'
    order by n.created_at desc, n.id
    limit p_limit
    offset p_offset;
end;
$function$;

CREATE OR REPLACE FUNCTION private.mark_notifications_read()
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  update public.notifications as n
  set read_at = now()
  where n.user_id = private.require_user_read()
    and n.read_at is null;
$function$;

CREATE OR REPLACE FUNCTION private.notify_application (
  p_participant_id uuid,
  p_kind           text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_app public.event_participants;
begin
  select * into strict v_app from public.event_participants as ep where ep.id = p_participant_id;
  perform private.create_notification(
    case when p_kind in ('applied', 'cancelled') then v_app.host_id else v_app.user_id end,
    case p_kind
      when 'applied' then 'application_received'
      when 'cancelled' then 'participation_cancelled'
      when 'revoked' then 'approval_revoked'
      when 'approved' then 'application_approved'
      when 'rejected' then 'application_rejected'
    end,
    v_app.event_id,
    v_app.id,
    'participant:' || v_app.id || ':' || p_kind
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.notify_event (
  p_event_id  uuid,
  p_kind      text,
  p_action_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_event public.events;
  v_key text;
  v_user uuid;
begin
  select * into strict v_event from public.events as e where e.id = p_event_id;
  if p_kind = 'cancelled' then
    v_key := 'event:' || v_event.id || ':cancelled';
  elsif p_kind = 'hidden' and p_action_id is not null then
    v_key := 'event:' || v_event.id || ':hidden:' || p_action_id;
    perform private.create_notification(v_event.host_id, 'event_hidden', v_event.id, null, v_key);
    if v_event.status = 'cancelled' or clock_timestamp() >= v_event.ends_at then
      return;
    end if;
  else
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  for v_user in
    select distinct ep.user_id
    from public.event_participants as ep
    where ep.event_id = v_event.id and ep.status in ('pending', 'approved')
    order by ep.user_id
  loop
    perform private.create_notification(v_user, 'event_' || p_kind, v_event.id, null, v_key);
  end loop;
end;
$function$;

CREATE OR REPLACE FUNCTION public.count_unread_notifications()
  RETURNS integer
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.count_unread_notifications();
$function$;

REVOKE ALL ON FUNCTION "public"."count_unread_notifications"() FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.delete_notification (
  p_notification_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.delete_notification(p_notification_id);
$function$;

REVOKE ALL ON FUNCTION "public"."delete_notification"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.get_my_notifications (
  p_limit  integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
  RETURNS TABLE (
    id                     uuid,
    type                   text,
    event_id               uuid,
    is_hidden              boolean,
    title                  text,
    starts_at              timestamp with time zone,
    ends_at                timestamp with time zone,
    participant_id         uuid,
    applicant_user_id      uuid,
    applicant_nickname     text,
    applicant_age_group    text,
    applicant_is_withdrawn boolean,
    is_read                boolean,
    created_at             timestamp with time zone
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.get_my_notifications(p_limit, p_offset);
$function$;

REVOKE ALL ON FUNCTION "public"."get_my_notifications"(integer, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.mark_notifications_read()
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.mark_notifications_read();
$function$;

REVOKE ALL ON FUNCTION "public"."mark_notifications_read"() FROM PUBLIC, "anon", "service_role";

CREATE POLICY "notifications_select_own" ON "public"."notifications"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.is_active_user() AS is_active_user) AND (user_id = ( SELECT auth.uid() AS uid)) AND (deleted_at IS NULL)));

REVOKE ALL ON FUNCTION "private"."count_unread_notifications"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."count_unread_notifications"() TO "authenticated";

REVOKE ALL ON FUNCTION "private"."create_notification"(uuid, text, uuid, uuid, text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."delete_notification"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."delete_notification"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."get_my_notifications"(integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_my_notifications"(integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."mark_notifications_read"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."mark_notifications_read"() TO "authenticated";

REVOKE ALL ON FUNCTION "private"."notify_event"(uuid, text, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."count_unread_notifications"() TO "authenticated";

REVOKE ALL ON FUNCTION "public"."count_unread_notifications"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."count_unread_notifications"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."delete_notification"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."delete_notification"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."delete_notification"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_notifications"(integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."get_my_notifications"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_notifications"(integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."mark_notifications_read"() TO "authenticated";

REVOKE ALL ON FUNCTION "public"."mark_notifications_read"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."mark_notifications_read"() TO "postgres";

REVOKE ALL ("created_at") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("created_at") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("deleted_at") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("deleted_at") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("event_id") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("event_id") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("id") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("id") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("participant_id") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("participant_id") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("read_at") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("read_at") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("type") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("type") ON TABLE "public"."notifications" TO "authenticated";

REVOKE ALL ("user_id") ON TABLE "public"."notifications" FROM "authenticated";

GRANT SELECT ("user_id") ON TABLE "public"."notifications" TO "authenticated";
