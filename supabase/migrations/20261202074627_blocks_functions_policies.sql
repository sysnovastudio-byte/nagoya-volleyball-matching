SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.approve_application (
  p_participant_id uuid,
  p_new_capacity   integer
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_app public.event_participants;
  v_event public.events;
  v_now timestamptz;
  v_approved bigint;
  v_increase boolean := false;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  select * into v_event from public.events as e where e.id = v_app.event_id;
  v_now := clock_timestamp();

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
end;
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
  )
  and not exists (
    select 1 from public.blocks as b
    where (b.blocker_id = p_self and b.blocked_id = p_other)
       or (b.blocker_id = p_other and b.blocked_id = p_self)
  );
$function$;

CREATE OR REPLACE FUNCTION private.set_block (
  p_user_id uuid,
  p_block   boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if p_user_id is null or p_user_id = v_uid then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  perform 1 from public.users as u
  where u.id in (v_uid, p_user_id)
  order by u.id
  for no key update;
  perform private.require_user_read();

  if not exists (select 1 from public.users as u where u.id = p_user_id) then
    raise exception using errcode = 'P0001', message = 'user_not_found';
  end if;

  if p_block then
    insert into public.blocks (blocker_id, blocked_id)
    values (v_uid, p_user_id)
    on conflict on constraint blocks_pkey do nothing;
  else
    delete from public.blocks as b
    where b.blocker_id = v_uid and b.blocked_id = p_user_id;
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.block_user (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.set_block(p_user_id, true);
$function$;

REVOKE ALL ON FUNCTION "public"."block_user"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.unblock_user (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.set_block(p_user_id, false);
$function$;

REVOKE ALL ON FUNCTION "public"."unblock_user"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE POLICY "blocks_select_own" ON "public"."blocks"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.is_active_user() AS is_active_user) AND (blocker_id = ( SELECT auth.uid() AS uid))));

REVOKE ALL ON FUNCTION "private"."set_block"(uuid, boolean) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."set_block"(uuid, boolean) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."block_user"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."block_user"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."block_user"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."unblock_user"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."unblock_user"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."unblock_user"(uuid) TO "postgres";

REVOKE ALL ON TABLE "public"."blocks" FROM "authenticated";

GRANT SELECT ON TABLE "public"."blocks" TO "authenticated";
