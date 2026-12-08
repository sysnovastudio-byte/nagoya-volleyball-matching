SET local check_function_bodies = off;

DROP FUNCTION "private"."approve_application"(uuid, integer);

DROP FUNCTION "public"."approve_application"(uuid, integer);

CREATE OR REPLACE FUNCTION private.approve_application (
  p_participant_id uuid,
  p_new_capacity   integer
)
  RETURNS TABLE (
    capacity_increased boolean,
    capacity           integer
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
#variable_conflict use_column
declare
  v_app public.event_participants;
  v_event public.events;
  v_now timestamptz;
  v_approved bigint;
  v_increase boolean := false;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  select * into v_event from public.events as e where e.id = v_app.event_id;
  v_now := private.clock_now();

  if v_app.status <> 'pending' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  v_approved := private.approved_count(v_event.id);
  if v_approved >= v_event.capacity then
    if v_event.capacity >= 100 then
      raise exception using errcode = 'P0001', message = 'capacity_max';
    end if;
    if p_new_capacity is distinct from v_event.capacity + 1 then
      raise exception using errcode = 'P0001', message = 'capacity_full';
    end if;
    v_increase := true;
  end if;

  -- すでにある申請はブロックの影響を受けない（11の3-1）。申請者が利用中かだけを判定する
  if not exists (
    select 1 from public.users as u
    where u.id = v_app.user_id and u.status = 'active' and u.role = 'user'
  ) then
    raise exception using errcode = 'P0001', message = 'counterpart_unavailable';
  end if;

  if v_increase then
    update public.events set capacity = v_event.capacity + 1 where id = v_event.id;
  end if;

  update public.event_participants
  set status = 'approved', decided_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'approved');

  return query select v_increase, case when v_increase then v_event.capacity + 1 else v_event.capacity end;
end;
$function$;

CREATE OR REPLACE FUNCTION public.approve_application (
  p_participant_id uuid,
  p_new_capacity   integer DEFAULT NULL::integer
)
  RETURNS TABLE (
    capacity_increased boolean,
    capacity           integer
  )
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select * from private.approve_application(p_participant_id, p_new_capacity);
$function$;

REVOKE ALL ON FUNCTION "public"."approve_application"(uuid, integer) FROM PUBLIC, "anon", "service_role";

REVOKE ALL ON FUNCTION "private"."approve_application"(uuid, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."approve_application"(uuid, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."approve_application"(uuid, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "private"."approve_application"(uuid, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."approve_application"(uuid, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."approve_application"(uuid, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."approve_application"(uuid, integer) TO "postgres";
