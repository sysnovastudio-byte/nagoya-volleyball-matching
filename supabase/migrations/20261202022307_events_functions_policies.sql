SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.add_event_photo (
  p_event_id            uuid,
  p_byte_size           integer,
  p_width               integer,
  p_height              integer,
  p_thumbnail_byte_size integer,
  p_thumbnail_width     integer,
  p_thumbnail_height    integer,
  p_consent_confirmed   boolean
)
  RETURNS TABLE (
    photo_id       uuid,
    storage_path   text,
    thumbnail_path text
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_event public.events;
  v_count integer;
  v_id uuid := gen_random_uuid();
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
  if v_event.status = 'cancelled' or clock_timestamp() >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'photo_not_allowed';
  end if;
  if p_consent_confirmed is not true then
    raise exception using errcode = 'P0001', message = 'photo_consent_required';
  end if;

  select count(*) into v_count from public.event_photos as ph where ph.event_id = v_event.id;
  if v_count >= 3 then
    raise exception using errcode = 'P0001', message = 'photo_limit';
  end if;

  begin
    insert into public.event_photos (
      id, event_id, host_id, sort_order, storage_path, byte_size, width, height,
      thumbnail_path, thumbnail_byte_size, thumbnail_width, thumbnail_height, consent_confirmed_at
    )
    values (
      v_id, v_event.id, v_uid, v_count + 1,
      v_event.id::text || '/' || v_id::text || '.jpg', p_byte_size, p_width, p_height,
      v_event.id::text || '/' || v_id::text || '_thumb.jpg', p_thumbnail_byte_size, p_thumbnail_width,
      p_thumbnail_height, clock_timestamp()
    );
  exception
    when check_violation or not_null_violation or numeric_value_out_of_range then
      raise exception using errcode = 'P0001', message = 'invalid_photo';
  end;

  return query select
    v_id,
    v_event.id::text || '/' || v_id::text || '.jpg',
    v_event.id::text || '/' || v_id::text || '_thumb.jpg';
end;
$function$;

CREATE OR REPLACE FUNCTION private.approved_count (
  p_event_id uuid
)
  RETURNS bigint
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select count(*)
  from public.event_participants as ep
  where ep.event_id = p_event_id and ep.status = 'approved';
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
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_event (
  p_event_id  uuid,
  p_host_id   uuid,
  p_status    text,
  p_hidden_at timestamp with time zone,
  p_ends_at   timestamp with time zone,
  p_viewer    uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select p_hidden_at is null
    and (
      (p_status <> 'cancelled' and now() <= p_ends_at)
      or (p_viewer is not null and (p_viewer = p_host_id or private.has_applied(p_event_id, p_viewer)))
    );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_event_photo (
  p_object_name text
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1
    from public.event_photos as p
    join public.events as e on e.id = p.event_id
    where split_part(p_object_name, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      and p.event_id = split_part(p_object_name, '/', 1)::uuid
      and p_object_name in (p.storage_path, p.thumbnail_path)
      and private.can_view_event(e.id, e.host_id, e.status, e.hidden_at, e.ends_at, private.current_member())
  );
$function$;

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
end;
$function$;

CREATE OR REPLACE FUNCTION private.check_event_change()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if (old.status = 'cancelled' and new.status <> 'cancelled')
    or (old.cancelled_at is not null and new.cancelled_at is distinct from old.cancelled_at)
    or (old.hidden_at is not null and new.hidden_at is distinct from old.hidden_at)
    or (old.hidden_by_host_at is not null and new.hidden_by_host_at is distinct from old.hidden_by_host_at)
  then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.create_event (
  p_client_request_id uuid,
  p_title             text,
  p_starts_at         timestamp with time zone,
  p_ends_at           timestamp with time zone,
  p_municipality      text,
  p_ward              text,
  p_target_levels     text[],
  p_kind              text,
  p_description       text,
  p_belongings        text,
  p_capacity          integer,
  p_fee               integer,
  p_website_url       text,
  p_venue_name        text,
  p_address           text,
  p_note              text
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_now timestamptz;
  v_id uuid;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if p_client_request_id is null then
    raise exception using errcode = 'P0001', message = 'invalid_event';
  end if;

  perform private.lock_rate_limit('create_event', v_uid);
  perform 1 from public.users as u where u.id = v_uid for share;
  perform private.require_member(true);

  select e.id into v_id
  from public.events as e
  where e.host_id = v_uid and e.client_request_id = p_client_request_id;
  if found then
    return v_id;
  end if;

  v_now := clock_timestamp();

  if (
    select count(*) from public.events as e
    where e.host_id = v_uid and e.created_at > v_now - interval '24 hours'
  ) >= private.rate_limit_of('create_event') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  if p_starts_at is null or p_starts_at <= v_now then
    raise exception using errcode = 'P0001', message = 'event_in_past';
  end if;
  if p_starts_at > v_now + interval '1 year' then
    raise exception using errcode = 'P0001', message = 'event_too_far';
  end if;

  begin
    insert into public.events (
      host_id, sport, title, starts_at, ends_at, municipality, ward, target_levels, kind,
      description, belongings, capacity, fee, website_url, client_request_id
    )
    values (
      v_uid, 'volleyball', p_title, p_starts_at, p_ends_at, p_municipality, p_ward, p_target_levels, p_kind,
      p_description, p_belongings, p_capacity, p_fee, p_website_url, p_client_request_id
    )
    returning id into v_id;

    insert into public.event_locations (event_id, venue_name, address, note)
    values (v_id, p_venue_name, p_address, p_note);
  exception
    when check_violation or not_null_violation then
      raise exception using errcode = 'P0001', message = 'invalid_event';
  end;

  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.current_member()
  RETURNS uuid
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select u.id
  from public.users as u
  where u.id = (select auth.uid())
    and u.status = 'active'
    and u.role = 'user';
$function$;

CREATE OR REPLACE FUNCTION private.event_state (
  p_status         text,
  p_hidden_at      timestamp with time zone,
  p_starts_at      timestamp with time zone,
  p_ends_at        timestamp with time zone,
  p_capacity       integer,
  p_approved_count bigint,
  p_now            timestamp with time zone
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case
    when p_hidden_at is not null then 'hidden'
    when p_status = 'cancelled' then 'cancelled'
    when p_now > p_ends_at then 'ended'
    when p_now >= p_starts_at then 'ongoing'
    when p_approved_count >= p_capacity then 'full'
    else 'open'
  end;
$function$;

CREATE OR REPLACE FUNCTION private.get_event (
  p_event_id uuid
)
  RETURNS TABLE (
    id                    uuid,
    title                 text,
    starts_at             timestamp with time zone,
    ends_at               timestamp with time zone,
    municipality          text,
    ward                  text,
    target_levels         text[],
    kind                  text,
    description           text,
    belongings            text,
    capacity              integer,
    remaining             integer,
    fee                   integer,
    website_url           text,
    host_nickname         text,
    state                 text,
    is_hidden             boolean,
    is_host               boolean,
    my_application_id     uuid,
    my_application_status text,
    my_can_reapply        boolean,
    approved_count        bigint,
    pending_count         bigint,
    photos                jsonb
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
#variable_conflict use_column
declare
  v_viewer uuid := private.current_member();
  v_event public.events;
  v_is_host boolean;
  v_applied boolean;
  v_approved bigint;
  v_app public.event_participants;
begin
  select * into v_event from public.events as e where e.id = p_event_id;
  if not found then
    return;
  end if;

  v_is_host := v_viewer is not null and v_viewer = v_event.host_id;
  v_applied := private.has_applied(v_event.id, v_viewer);

  if v_event.hidden_at is not null then
    if not (v_is_host or v_applied) then
      return;
    end if;
  elsif not private.can_view_event(
    v_event.id, v_event.host_id, v_event.status, v_event.hidden_at, v_event.ends_at, v_viewer
  ) then
    return;
  end if;

  if v_applied then
    select * into v_app
    from public.event_participants as ep
    where ep.event_id = v_event.id and ep.user_id = v_viewer
    order by ep.attempt_no desc
    limit 1;
  end if;

  -- 非表示：開催日時と、見ている人との関係だけ（人数・写真・公開の項目は返さない）
  if v_event.hidden_at is not null then
    return query select
      v_event.id, null::text, v_event.starts_at, v_event.ends_at, null::text, null::text, null::text[],
      null::text, null::text, null::text, null::integer, null::integer, null::integer, null::text,
      null::text, 'hidden'::text, true, v_is_host, v_app.id, v_app.status,
      false, null::bigint, null::bigint, '[]'::jsonb;
    return;
  end if;

  v_approved := private.approved_count(v_event.id);

  return query select
    v_event.id,
    v_event.title,
    v_event.starts_at,
    v_event.ends_at,
    v_event.municipality,
    v_event.ward,
    v_event.target_levels,
    v_event.kind,
    v_event.description,
    v_event.belongings,
    v_event.capacity,
    greatest(v_event.capacity - v_approved, 0)::integer,
    v_event.fee,
    v_event.website_url,
    (select p.nickname from public.profiles as p where p.user_id = v_event.host_id),
    private.event_state(
      v_event.status, v_event.hidden_at, v_event.starts_at, v_event.ends_at, v_event.capacity,
      v_approved, now()
    ),
    false,
    v_is_host,
    v_app.id,
    v_app.status,
    coalesce(v_app.status in ('cancelled', 'retracted') and v_app.attempt_no < 3, false),
    case when v_is_host then v_approved end,
    case when v_is_host then (
      select count(*) from public.event_participants as ep
      where ep.event_id = v_event.id and ep.status = 'pending'
    ) end,
    coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', ph.id,
          'storage_path', ph.storage_path,
          'width', ph.width,
          'height', ph.height,
          'thumbnail_path', ph.thumbnail_path,
          'thumbnail_width', ph.thumbnail_width,
          'thumbnail_height', ph.thumbnail_height
        )
        order by ph.sort_order
      )
      from public.event_photos as ph
      where ph.event_id = v_event.id
    ), '[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION private.get_my_events (
  p_limit  integer,
  p_offset integer
)
  RETURNS TABLE (
    id             uuid,
    is_hidden      boolean,
    title          text,
    starts_at      timestamp with time zone,
    ends_at        timestamp with time zone,
    state          text,
    capacity       integer,
    approved_count bigint,
    pending_count  bigint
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
      e.id,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      case when e.hidden_at is null then private.event_state(
        e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), v_now
      ) end,
      case when e.hidden_at is null then e.capacity end,
      case when e.hidden_at is null then private.approved_count(e.id) end,
      case when e.hidden_at is null then (
        select count(*) from public.event_participants as ep
        where ep.event_id = e.id and ep.status = 'pending'
      ) end
    from public.events as e
    where e.host_id = v_uid
      and e.hidden_by_host_at is null
    order by e.starts_at, e.id
    limit p_limit
    offset p_offset;
end;
$function$;

CREATE OR REPLACE FUNCTION private.has_applied (
  p_event_id uuid,
  p_user_id  uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select p_user_id is not null and exists (
    select 1
    from public.event_participants as ep
    where ep.event_id = p_event_id and ep.user_id = p_user_id
  );
$function$;

CREATE OR REPLACE FUNCTION private.has_applied_event (
  p_event_id uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.has_applied(p_event_id, (select auth.uid()));
$function$;

CREATE OR REPLACE FUNCTION private.has_hosted_events()
  RETURNS boolean
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := private.require_user_read();
begin
  return exists (select 1 from public.events as e where e.host_id = v_uid);
end;
$function$;

CREATE OR REPLACE FUNCTION private.hide_my_event (
  p_event_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := private.require_user_read();
  v_event public.events;
  v_now timestamptz;
begin
  select * into v_event
  from public.events as e
  where e.id = p_event_id and e.host_id = v_uid
  for no key update;
  if not found or v_event.hidden_by_host_at is not null then
    raise exception using errcode = 'P0001', message = 'event_not_found';
  end if;

  v_now := clock_timestamp();
  if not (v_event.hidden_at is not null or v_event.status = 'cancelled' or v_now > v_event.ends_at) then
    raise exception using errcode = 'P0001', message = 'not_hideable';
  end if;

  update public.events
  set hidden_by_host_at = v_now
  where id = v_event.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.list_events (
  p_date_from    date,
  p_date_to      date,
  p_municipality text,
  p_ward         text,
  p_availability text,
  p_limit        integer,
  p_offset       integer
)
  RETURNS TABLE (
    id             uuid,
    title          text,
    starts_at      timestamp with time zone,
    ends_at        timestamp with time zone,
    municipality   text,
    ward           text,
    target_levels  text[],
    kind           text,
    description    text,
    belongings     text,
    capacity       integer,
    remaining      integer,
    fee            integer,
    host_nickname  text,
    state          text,
    thumbnail_path text,
    total_count    bigint
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
#variable_conflict use_column
declare
  v_now timestamptz := now();
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;
  if (p_ward is not null and p_municipality is distinct from 'nagoya')
    or (p_availability is not null and p_availability not in ('open', 'full'))
    or (p_date_from is not null and p_date_to is not null and p_date_from > p_date_to)
  then
    raise exception using errcode = 'P0001', message = 'invalid_filter';
  end if;

  return query
    with candidates as (
      select
        e.*,
        private.event_state(
          e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity,
          private.approved_count(e.id), v_now
        ) as current_state,
        private.approved_count(e.id) as approved
      from public.events as e
      where e.hidden_at is null
        and e.status <> 'cancelled'
        and e.starts_at > v_now
        and (p_date_from is null or e.starts_at >= (p_date_from::timestamp at time zone 'Asia/Tokyo'))
        and (p_date_to is null or e.starts_at < ((p_date_to + 1)::timestamp at time zone 'Asia/Tokyo'))
        and (p_municipality is null or e.municipality = p_municipality)
        and (p_ward is null or e.ward = p_ward)
    )
    select
      c.id,
      c.title,
      c.starts_at,
      c.ends_at,
      c.municipality,
      c.ward,
      c.target_levels,
      c.kind,
      c.description,
      c.belongings,
      c.capacity,
      greatest(c.capacity - c.approved, 0)::integer,
      c.fee,
      p.nickname,
      c.current_state,
      ph.thumbnail_path,
      count(*) over ()
    from candidates as c
    left join public.profiles as p on p.user_id = c.host_id
    left join public.event_photos as ph on ph.event_id = c.id and ph.sort_order = 1
    where p_availability is null or c.current_state = p_availability
    order by c.starts_at, c.id
    limit p_limit
    offset p_offset;
end;
$function$;

CREATE OR REPLACE FUNCTION private.lock_rate_limit (
  p_action  text,
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select pg_advisory_xact_lock(hashtextextended(p_action || ':' || p_user_id::text, 0));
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
  end;
$function$;

CREATE OR REPLACE FUNCTION public.add_event_photo (
  p_event_id            uuid,
  p_byte_size           integer,
  p_width               integer,
  p_height              integer,
  p_thumbnail_byte_size integer,
  p_thumbnail_width     integer,
  p_thumbnail_height    integer,
  p_consent_confirmed   boolean
)
  RETURNS TABLE (
    photo_id       uuid,
    storage_path   text,
    thumbnail_path text
  )
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select * from private.add_event_photo(
    p_event_id, p_byte_size, p_width, p_height,
    p_thumbnail_byte_size, p_thumbnail_width, p_thumbnail_height, p_consent_confirmed
  );
$function$;

REVOKE ALL ON FUNCTION "public"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.cancel_event (
  p_event_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.cancel_event(p_event_id);
$function$;

REVOKE ALL ON FUNCTION "public"."cancel_event"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.create_event (
  p_client_request_id uuid,
  p_title             text,
  p_starts_at         timestamp with time zone,
  p_ends_at           timestamp with time zone,
  p_municipality      text,
  p_ward              text,
  p_target_levels     text[],
  p_kind              text,
  p_description       text,
  p_belongings        text,
  p_capacity          integer,
  p_fee               integer,
  p_website_url       text,
  p_venue_name        text,
  p_address           text,
  p_note              text
)
  RETURNS uuid
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.create_event(
    p_client_request_id, p_title, p_starts_at, p_ends_at, p_municipality, p_ward, p_target_levels, p_kind,
    p_description, p_belongings, p_capacity, p_fee, p_website_url, p_venue_name, p_address, p_note
  );
$function$;

REVOKE ALL
  ON FUNCTION "public"."create_event"(uuid, text, timestamp WITH time zone, timestamp
    WITH time zone, text, text, text[], text, text, text, integer, integer, text, text, text, text)
  FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.get_event (
  p_event_id uuid
)
  RETURNS TABLE (
    id                    uuid,
    title                 text,
    starts_at             timestamp with time zone,
    ends_at               timestamp with time zone,
    municipality          text,
    ward                  text,
    target_levels         text[],
    kind                  text,
    description           text,
    belongings            text,
    capacity              integer,
    remaining             integer,
    fee                   integer,
    website_url           text,
    host_nickname         text,
    state                 text,
    is_hidden             boolean,
    is_host               boolean,
    my_application_id     uuid,
    my_application_status text,
    my_can_reapply        boolean,
    approved_count        bigint,
    pending_count         bigint,
    photos                jsonb
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.get_event(p_event_id);
$function$;

REVOKE ALL ON FUNCTION "public"."get_event"(uuid) FROM PUBLIC, "service_role";

CREATE OR REPLACE FUNCTION public.get_my_events (
  p_limit  integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
  RETURNS TABLE (
    id             uuid,
    is_hidden      boolean,
    title          text,
    starts_at      timestamp with time zone,
    ends_at        timestamp with time zone,
    state          text,
    capacity       integer,
    approved_count bigint,
    pending_count  bigint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.get_my_events(p_limit, p_offset);
$function$;

REVOKE ALL ON FUNCTION "public"."get_my_events"(integer, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.has_hosted_events()
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.has_hosted_events();
$function$;

REVOKE ALL ON FUNCTION "public"."has_hosted_events"() FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.hide_my_event (
  p_event_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.hide_my_event(p_event_id);
$function$;

REVOKE ALL ON FUNCTION "public"."hide_my_event"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.list_events (
  p_date_from    date    DEFAULT NULL::date,
  p_date_to      date    DEFAULT NULL::date,
  p_municipality text    DEFAULT NULL::text,
  p_ward         text    DEFAULT NULL::text,
  p_availability text    DEFAULT NULL::text,
  p_limit        integer DEFAULT 10,
  p_offset       integer DEFAULT 0
)
  RETURNS TABLE (
    id             uuid,
    title          text,
    starts_at      timestamp with time zone,
    ends_at        timestamp with time zone,
    municipality   text,
    ward           text,
    target_levels  text[],
    kind           text,
    description    text,
    belongings     text,
    capacity       integer,
    remaining      integer,
    fee            integer,
    host_nickname  text,
    state          text,
    thumbnail_path text,
    total_count    bigint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.list_events(
    p_date_from, p_date_to, p_municipality, p_ward, p_availability, p_limit, p_offset
  );
$function$;

REVOKE ALL ON FUNCTION "public"."list_events"(date, date, text, text, text, integer, integer) FROM PUBLIC, "service_role";

CREATE TRIGGER event_locations_immutable
  BEFORE UPDATE ON public.event_locations
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('event_id');

CREATE TRIGGER event_locations_updated_at
  BEFORE UPDATE ON public.event_locations
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE TRIGGER event_photos_no_update
  BEFORE UPDATE ON public.event_photos
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_update();

CREATE TRIGGER events_immutable
  BEFORE UPDATE ON public.events
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('id', 'host_id', 'sport', 'client_request_id', 'created_at');

CREATE TRIGGER events_status_change
  BEFORE UPDATE ON public.events
  FOR EACH ROW
  EXECUTE FUNCTION private.check_event_change();

CREATE TRIGGER events_updated_at
  BEFORE UPDATE ON public.events
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE POLICY "event_locations_select_allowed" ON "public"."event_locations"
  FOR SELECT
  TO "authenticated"
  USING (private.can_read_event_location(event_id));

CREATE POLICY "events_select_visible" ON "public"."events"
  FOR SELECT
  TO "authenticated"
  USING
    (((hidden_at IS NULL) AND ( SELECT private.is_active_user() AS is_active_user) AND (((status <> 'cancelled'::text) AND (ends_at >= now())) OR (host_id = ( SELECT auth.uid() AS
    uid)) OR private.has_applied_event(id))));

CREATE POLICY "event_photos_select_viewable" ON "storage"."objects"
  FOR SELECT
  TO "anon", "authenticated"
  USING (((bucket_id = 'event-photos'::text) AND private.can_view_event_photo(name)));

REVOKE ALL ON FUNCTION "private"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."approved_count"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."can_read_event_location"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."can_read_event_location"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."can_view_event"(uuid, uuid, text, timestamp WITH time zone, timestamp WITH time zone, uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."can_view_event_photo"(text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."can_view_event_photo"(text) TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "private"."cancel_event"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."cancel_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."check_event_change"() FROM PUBLIC;

REVOKE ALL
  ON FUNCTION "private"."create_event"(uuid, text, timestamp WITH time zone, timestamp
    WITH time zone, text, text, text[], text, text, text, integer, integer, text, text, text, text)
  FROM PUBLIC;

GRANT EXECUTE
  ON FUNCTION "private"."create_event"(uuid, text, timestamp WITH time zone, timestamp
    WITH time zone, text, text, text[], text, text, text, integer, integer, text, text, text, text)
  TO "authenticated";

REVOKE ALL ON FUNCTION "private"."current_member"() FROM PUBLIC;

REVOKE ALL
  ON FUNCTION "private"."event_state"(text, timestamp WITH time zone, timestamp WITH time zone, timestamp WITH time zone, integer, bigint, timestamp WITH time zone)
  FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."get_event"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_event"(uuid) TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "private"."get_my_events"(integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_my_events"(integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."has_applied"(uuid, uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."has_applied_event"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."has_applied_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."has_hosted_events"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."has_hosted_events"() TO "authenticated";

REVOKE ALL ON FUNCTION "private"."hide_my_event"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."hide_my_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."list_events"(date, date, text, text, text, integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."list_events"(date, date, text, text, text, integer, integer) TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "private"."lock_rate_limit"(text, uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."rate_limit_of"(text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."cancel_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."cancel_event"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."cancel_event"(uuid) TO "postgres";

GRANT EXECUTE
  ON FUNCTION "public"."create_event"(uuid, text, timestamp WITH time zone, timestamp
    WITH time zone, text, text, text[], text, text, text, integer, integer, text, text, text, text)
  TO "authenticated";

REVOKE ALL
  ON FUNCTION "public"."create_event"(uuid, text, timestamp WITH time zone, timestamp
    WITH time zone, text, text, text[], text, text, text, integer, integer, text, text, text, text)
  FROM "postgres";

GRANT EXECUTE
  ON FUNCTION "public"."create_event"(uuid, text, timestamp WITH time zone, timestamp
    WITH time zone, text, text, text[], text, text, text, integer, integer, text, text, text, text)
  TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_event"(uuid) TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "public"."get_event"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_event"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_events"(integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."get_my_events"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_my_events"(integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."has_hosted_events"() TO "authenticated";

REVOKE ALL ON FUNCTION "public"."has_hosted_events"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."has_hosted_events"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."hide_my_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."hide_my_event"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."hide_my_event"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_events"(date, date, text, text, text, integer, integer) TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "public"."list_events"(date, date, text, text, text, integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_events"(date, date, text, text, text, integer, integer) TO "postgres";

REVOKE ALL ON TABLE "public"."event_locations" FROM "authenticated";

GRANT SELECT ON TABLE "public"."event_locations" TO "authenticated";

REVOKE ALL ("belongings") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("belongings") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("cancelled_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("cancelled_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("capacity") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("capacity") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("created_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("created_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("description") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("description") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("ends_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("ends_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("fee") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("fee") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("hidden_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("hidden_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("hidden_by_host_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("hidden_by_host_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("host_id") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("host_id") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("id") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("id") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("kind") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("kind") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("municipality") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("municipality") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("sport") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("sport") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("starts_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("starts_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("status") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("status") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("target_levels") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("target_levels") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("title") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("title") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("updated_at") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("updated_at") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("ward") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("ward") ON TABLE "public"."events" TO "authenticated";

REVOKE ALL ("website_url") ON TABLE "public"."events" FROM "authenticated";

GRANT SELECT ("website_url") ON TABLE "public"."events" TO "authenticated";
