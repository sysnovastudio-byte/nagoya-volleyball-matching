SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.apply_to_event (
  p_event_id uuid
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_host uuid;
  v_event public.events;
  v_now timestamptz;
  v_attempts integer;
  v_id uuid;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  perform private.lock_rate_limit('apply_to_event', v_uid);

  -- 主催者（変わらない列）をロックの前に求める
  select e.host_id into v_host from public.events as e where e.id = p_event_id;

  perform 1 from public.users as u
  where u.id in (v_uid, v_host)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = p_event_id
  for no key update;
  if not found or v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'event_not_found';
  end if;
  if v_event.host_id = v_uid then
    raise exception using errcode = 'P0001', message = 'own_event';
  end if;

  v_now := clock_timestamp();
  if v_event.status = 'cancelled' or v_now >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  if exists (
    select 1 from public.event_participants as ep
    where ep.event_id = v_event.id and ep.user_id = v_uid and ep.status in ('pending', 'approved')
  ) then
    raise exception using errcode = 'P0001', message = 'already_applied';
  end if;
  if exists (
    select 1 from public.event_participants as ep
    where ep.event_id = v_event.id and ep.user_id = v_uid and ep.status in ('rejected', 'revoked')
  ) then
    raise exception using errcode = 'P0001', message = 'reapply_not_allowed';
  end if;
  select count(*) into v_attempts
  from public.event_participants as ep
  where ep.event_id = v_event.id and ep.user_id = v_uid;
  if v_attempts >= 3 then
    raise exception using errcode = 'P0001', message = 'application_limit';
  end if;

  if (
    select count(*) from public.event_participants as ep
    where ep.user_id = v_uid and ep.applied_at > v_now - interval '24 hours'
  ) >= private.rate_limit_of('apply_to_event') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  perform private.assert_counterpart_available(v_uid, v_event.host_id);

  begin
    insert into public.event_participants (event_id, host_id, user_id, attempt_no, status, applied_at)
    values (v_event.id, v_event.host_id, v_uid, v_attempts + 1, 'pending', clock_timestamp())
    returning id into v_id;
  exception
    when unique_violation then
      raise exception using errcode = 'P0001', message = 'already_applied';
  end;

  perform private.notify_application(v_id, 'applied');
  return v_id;
end;
$function$;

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

  perform private.assert_counterpart_available(v_event.host_id, v_app.user_id);

  if v_increase then
    update public.events set capacity = v_event.capacity + 1 where id = v_event.id;
  end if;

  update public.event_participants
  set status = 'approved', decided_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'approved');
end;
$function$;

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
  if not exists (
    select 1 from public.users as u
    where u.id = p_other and u.status = 'active' and u.role = 'user'
  ) then
    raise exception using errcode = 'P0001', message = 'counterpart_unavailable';
  end if;
  -- PR 6：p_self と p_other のどちらかがブロックしていれば、同じコードで断る
end;
$function$;

CREATE OR REPLACE FUNCTION private.can_read_event_location (
  p_event_id uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1
    from public.events as e
    join public.users as u on u.id = e.host_id
    where e.id = p_event_id
      and e.host_id = (select auth.uid())
      and e.hidden_at is null
      and u.status = 'active'
      and u.role = 'user'
  )
  or exists (
    select 1
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    join public.users as u on u.id = ep.user_id
    where ep.event_id = p_event_id
      and ep.user_id = (select auth.uid())
      and ep.status = 'approved'
      and e.hidden_at is null
      and e.status <> 'cancelled'
      and now() <= e.ends_at
      and u.status = 'active'
      and u.role = 'user'
  );
$function$;

CREATE OR REPLACE FUNCTION private.cancel_participation (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_applicant(p_participant_id);
  v_now := clock_timestamp();

  if v_app.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'cancelled', cancelled_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'cancelled');
end;
$function$;

CREATE OR REPLACE FUNCTION private.check_participant_change()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if new.status is distinct from old.status and (old.status, new.status) not in (
    ('pending', 'approved'), ('pending', 'rejected'), ('pending', 'retracted'),
    ('approved', 'cancelled'), ('approved', 'revoked')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  if (old.decided_at is not null and new.decided_at is distinct from old.decided_at)
    or (old.cancelled_at is not null and new.cancelled_at is distinct from old.cancelled_at)
    or (old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at)
    or (old.revoke_reason is not null and new.revoke_reason is distinct from old.revoke_reason)
    or (old.retracted_at is not null and new.retracted_at is distinct from old.retracted_at)
    or (old.hidden_by_user_at is not null and new.hidden_by_user_at is distinct from old.hidden_by_user_at)
  then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.check_participant_insert()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if new.status <> 'pending' or new.hidden_by_user_at is not null then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.get_my_participations (
  p_limit  integer,
  p_offset integer
)
  RETURNS TABLE (
    participant_id uuid,
    event_id       uuid,
    status         text,
    applied_at     timestamp with time zone,
    decided_at     timestamp with time zone,
    cancelled_at   timestamp with time zone,
    revoked_at     timestamp with time zone,
    retracted_at   timestamp with time zone,
    is_hidden      boolean,
    title          text,
    starts_at      timestamp with time zone,
    ends_at        timestamp with time zone,
    state          text,
    can_reapply    boolean,
    can_hide       boolean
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
    with latest as (
      select distinct on (ep.event_id) ep.*
      from public.event_participants as ep
      where ep.user_id = v_uid
      order by ep.event_id, ep.attempt_no desc
    )
    select
      l.id,
      l.event_id,
      l.status,
      l.applied_at,
      l.decided_at,
      l.cancelled_at,
      l.revoked_at,
      l.retracted_at,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      case when e.hidden_at is null then private.event_state(
        e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), v_now
      ) end,
      e.hidden_at is null and e.status <> 'cancelled' and v_now < e.starts_at
        and l.status in ('cancelled', 'retracted') and l.attempt_no < 3,
      l.status in ('rejected', 'cancelled', 'retracted', 'revoked')
        or e.hidden_at is not null or e.status = 'cancelled' or v_now > e.ends_at
    from latest as l
    join public.events as e on e.id = l.event_id
    where l.hidden_by_user_at is null
    order by e.starts_at, e.id
    limit p_limit
    offset p_offset;
end;
$function$;

CREATE OR REPLACE FUNCTION private.hide_my_participation (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := private.require_user_read();
  v_app public.event_participants;
  v_event public.events;
  v_now timestamptz;
begin
  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id and ep.user_id = v_uid
  for update;
  if not found or v_app.hidden_by_user_at is not null then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  select * into v_event from public.events as e where e.id = v_app.event_id;
  v_now := clock_timestamp();
  if not (
    v_app.status in ('rejected', 'cancelled', 'retracted', 'revoked')
    or v_event.hidden_at is not null
    or v_event.status = 'cancelled'
    or v_now > v_event.ends_at
  ) then
    raise exception using errcode = 'P0001', message = 'not_hideable';
  end if;

  update public.event_participants
  set hidden_by_user_at = v_now
  where id = v_app.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.is_event_unhidden (
  p_event_id uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1 from public.events as e where e.id = p_event_id and e.hidden_at is null
  );
$function$;

CREATE OR REPLACE FUNCTION private.list_event_applicants (
  p_event_id uuid,
  p_limit    integer,
  p_offset   integer
)
  RETURNS TABLE (
    participant_id   uuid,
    user_id          uuid,
    status           text,
    applied_at       timestamp with time zone,
    decided_at       timestamp with time zone,
    nickname         text,
    experience_level text,
    bio              text,
    gender           text,
    age_group        text,
    is_withdrawn     boolean,
    capacity         integer,
    approved_count   bigint,
    can_approve      boolean,
    can_reject       boolean,
    total_count      bigint
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
#variable_conflict use_column
declare
  v_uid uuid := private.require_user_read();
  v_event public.events;
  v_approved bigint;
  v_open boolean;
begin
  if p_limit is null or p_limit < 1 or p_limit > 100 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;

  select * into v_event from public.events as e where e.id = p_event_id and e.host_id = v_uid;
  if not found or v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'event_not_found';
  end if;

  v_approved := private.approved_count(v_event.id);
  v_open := v_event.status <> 'cancelled' and clock_timestamp() < v_event.starts_at;

  return query
    with latest as (
      select distinct on (ep.user_id) ep.*
      from public.event_participants as ep
      where ep.event_id = v_event.id
      order by ep.user_id, ep.attempt_no desc
    )
    select
      l.id,
      l.user_id,
      l.status,
      l.applied_at,
      l.decided_at,
      p.nickname,
      p.experience_level,
      p.bio,
      p.gender,
      private.age_group_of(b.birthdate),
      u.status in ('withdrawing', 'withdrawn'),
      v_event.capacity,
      v_approved,
      v_open and l.status = 'pending' and (v_approved < v_event.capacity or v_event.capacity < 100),
      v_open and l.status = 'pending',
      count(*) over ()
    from latest as l
    join public.users as u on u.id = l.user_id
    left join public.profiles as p on p.user_id = l.user_id
    left join private.user_birthdates as b on b.user_id = l.user_id
    order by l.applied_at, l.id
    limit p_limit
    offset p_offset;
end;
$function$;

CREATE OR REPLACE FUNCTION private.lock_application_as_applicant (
  p_participant_id uuid
)
  RETURNS public.event_participants
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_ref public.event_participants;
  v_event public.events;
  v_app public.event_participants;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  select * into v_ref from public.event_participants as ep where ep.id = p_participant_id;
  if not found or v_ref.user_id <> v_uid then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  perform 1 from public.users as u
  where u.id in (v_uid, v_ref.host_id)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = v_ref.event_id
  for no key update;

  if v_event.hidden_at is not null or v_event.status = 'cancelled' or clock_timestamp() >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id
  for update;
  return v_app;
end;
$function$;

CREATE OR REPLACE FUNCTION private.lock_application_as_host (
  p_participant_id uuid
)
  RETURNS public.event_participants
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_ref public.event_participants;
  v_event public.events;
  v_app public.event_participants;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  select * into v_ref from public.event_participants as ep where ep.id = p_participant_id;
  if not found or v_ref.host_id <> v_uid then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  perform 1 from public.users as u
  where u.id in (v_uid, v_ref.user_id)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = v_ref.event_id
  for no key update;
  if v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  if v_event.status = 'cancelled' or clock_timestamp() >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id
  for update;
  return v_app;
end;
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
begin
  -- PR 7：notifications に追加する
  null;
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
  end;
$function$;

CREATE OR REPLACE FUNCTION private.reject_application (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  v_now := clock_timestamp();

  if v_app.status <> 'pending' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'rejected', decided_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'rejected');
end;
$function$;

CREATE OR REPLACE FUNCTION private.retract_application (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_applicant(p_participant_id);
  v_now := clock_timestamp();

  if v_app.status <> 'pending' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'retracted', retracted_at = v_now
  where id = v_app.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.revoke_approval (
  p_participant_id uuid,
  p_reason         text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  v_now := clock_timestamp();

  if v_app.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  begin
    update public.event_participants
    set status = 'revoked', revoked_at = v_now, revoke_reason = p_reason
    where id = v_app.id;
  exception
    when check_violation then
      raise exception using errcode = 'P0001', message = 'invalid_reason';
  end;

  perform private.notify_application(v_app.id, 'revoked');
end;
$function$;

CREATE OR REPLACE FUNCTION public.apply_to_event (
  p_event_id uuid
)
  RETURNS uuid
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.apply_to_event(p_event_id);
$function$;

REVOKE ALL ON FUNCTION "public"."apply_to_event"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.approve_application (
  p_participant_id uuid,
  p_new_capacity   integer DEFAULT NULL::integer
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.approve_application(p_participant_id, p_new_capacity);
$function$;

REVOKE ALL ON FUNCTION "public"."approve_application"(uuid, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.cancel_participation (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.cancel_participation(p_participant_id);
$function$;

REVOKE ALL ON FUNCTION "public"."cancel_participation"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.get_my_participations (
  p_limit  integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
  RETURNS TABLE (
    participant_id uuid,
    event_id       uuid,
    status         text,
    applied_at     timestamp with time zone,
    decided_at     timestamp with time zone,
    cancelled_at   timestamp with time zone,
    revoked_at     timestamp with time zone,
    retracted_at   timestamp with time zone,
    is_hidden      boolean,
    title          text,
    starts_at      timestamp with time zone,
    ends_at        timestamp with time zone,
    state          text,
    can_reapply    boolean,
    can_hide       boolean
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.get_my_participations(p_limit, p_offset);
$function$;

REVOKE ALL ON FUNCTION "public"."get_my_participations"(integer, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.hide_my_participation (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.hide_my_participation(p_participant_id);
$function$;

REVOKE ALL ON FUNCTION "public"."hide_my_participation"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.list_event_applicants (
  p_event_id uuid,
  p_limit    integer DEFAULT 100,
  p_offset   integer DEFAULT 0
)
  RETURNS TABLE (
    participant_id   uuid,
    user_id          uuid,
    status           text,
    applied_at       timestamp with time zone,
    decided_at       timestamp with time zone,
    nickname         text,
    experience_level text,
    bio              text,
    gender           text,
    age_group        text,
    is_withdrawn     boolean,
    capacity         integer,
    approved_count   bigint,
    can_approve      boolean,
    can_reject       boolean,
    total_count      bigint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.list_event_applicants(p_event_id, p_limit, p_offset);
$function$;

REVOKE ALL ON FUNCTION "public"."list_event_applicants"(uuid, integer, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.reject_application (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.reject_application(p_participant_id);
$function$;

REVOKE ALL ON FUNCTION "public"."reject_application"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.retract_application (
  p_participant_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.retract_application(p_participant_id);
$function$;

REVOKE ALL ON FUNCTION "public"."retract_application"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.revoke_approval (
  p_participant_id uuid,
  p_reason         text
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.revoke_approval(p_participant_id, p_reason);
$function$;

REVOKE ALL ON FUNCTION "public"."revoke_approval"(uuid, text) FROM PUBLIC, "anon", "service_role";

CREATE TRIGGER event_participants_immutable
  BEFORE UPDATE ON public.event_participants
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('id', 'event_id', 'host_id', 'user_id', 'attempt_no', 'applied_at');

CREATE TRIGGER event_participants_insert_check
  BEFORE INSERT ON public.event_participants
  FOR EACH ROW
  EXECUTE FUNCTION private.check_participant_insert();

CREATE TRIGGER event_participants_status_change
  BEFORE UPDATE ON public.event_participants
  FOR EACH ROW
  EXECUTE FUNCTION private.check_participant_change();

CREATE TRIGGER event_participants_updated_at
  BEFORE UPDATE ON public.event_participants
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE POLICY "event_participants_select_own_or_host" ON "public"."event_participants"
  FOR SELECT
  TO "authenticated"
  USING
    ((( SELECT private.is_active_user() AS is_active_user) AND ((user_id = ( SELECT auth.uid() AS uid)) OR ((host_id = ( SELECT auth.uid() AS uid)) AND
    private.is_event_unhidden(event_id)))));

REVOKE ALL ON FUNCTION "private"."apply_to_event"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."apply_to_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."approve_application"(uuid, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."approve_application"(uuid, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."assert_counterpart_available"(uuid, uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."cancel_participation"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."cancel_participation"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."check_participant_change"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."check_participant_insert"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."get_my_participations"(integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_my_participations"(integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."hide_my_participation"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."hide_my_participation"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."is_event_unhidden"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."is_event_unhidden"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."list_event_applicants"(uuid, integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."list_event_applicants"(uuid, integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."lock_application_as_applicant"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."lock_application_as_host"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."notify_application"(uuid, text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."reject_application"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."reject_application"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."retract_application"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."retract_application"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."revoke_approval"(uuid, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."revoke_approval"(uuid, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."apply_to_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."apply_to_event"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."apply_to_event"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."approve_application"(uuid, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."approve_application"(uuid, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."approve_application"(uuid, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."cancel_participation"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."cancel_participation"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."cancel_participation"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_participations"(integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."get_my_participations"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_participations"(integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."hide_my_participation"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."hide_my_participation"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."hide_my_participation"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_event_applicants"(uuid, integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."list_event_applicants"(uuid, integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_event_applicants"(uuid, integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."reject_application"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."reject_application"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."reject_application"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."retract_application"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."retract_application"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."retract_application"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."revoke_approval"(uuid, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."revoke_approval"(uuid, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."revoke_approval"(uuid, text) TO "postgres";

REVOKE ALL ("applied_at") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("applied_at") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("attempt_no") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("attempt_no") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("cancelled_at") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("cancelled_at") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("decided_at") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("decided_at") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("event_id") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("event_id") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("host_id") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("host_id") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("id") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("id") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("retracted_at") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("retracted_at") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("revoked_at") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("revoked_at") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("status") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("status") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("updated_at") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("updated_at") ON TABLE "public"."event_participants" TO "authenticated";

REVOKE ALL ("user_id") ON TABLE "public"."event_participants" FROM "authenticated";

GRANT SELECT ("user_id") ON TABLE "public"."event_participants" TO "authenticated";
