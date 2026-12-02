SET local check_function_bodies = off;

DROP FUNCTION "private"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean);

DROP FUNCTION "private"."require_member"(boolean);

DROP FUNCTION "private"."require_user_read"();

DROP FUNCTION "public"."add_event_photo"(uuid, integer, integer, integer, integer, integer, integer, boolean);

CREATE OR REPLACE FUNCTION private.add_event_photo (
  p_host_id             uuid,
  p_event_id            uuid,
  p_photo_id            uuid,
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
  v_uid uuid := p_host_id;
  v_event public.events;
  v_count integer;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if p_photo_id is null then
    raise exception using errcode = 'P0001', message = 'invalid_photo';
  end if;
  perform 1 from public.users as u where u.id = v_uid for share;
  perform private.require_member_of(v_uid, true);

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
      p_photo_id, v_event.id, v_uid, v_count + 1,
      v_event.id::text || '/' || p_photo_id::text || '.jpg', p_byte_size, p_width, p_height,
      v_event.id::text || '/' || p_photo_id::text || '_thumb.jpg', p_thumbnail_byte_size, p_thumbnail_width,
      p_thumbnail_height, clock_timestamp()
    );
  exception
    when check_violation or not_null_violation or numeric_value_out_of_range or unique_violation then
      raise exception using errcode = 'P0001', message = 'invalid_photo';
  end;

  return query select
    p_photo_id,
    v_event.id::text || '/' || p_photo_id::text || '.jpg',
    v_event.id::text || '/' || p_photo_id::text || '_thumb.jpg';
end;
$function$;

CREATE OR REPLACE FUNCTION private.require_member (
  p_require_profile boolean DEFAULT true
)
  RETURNS uuid
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.require_member_of(auth.uid(), p_require_profile);
$function$;

CREATE OR REPLACE FUNCTION private.require_member_of (
  p_uid             uuid,
  p_require_profile boolean
)
  RETURNS uuid
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := private.require_user_read_of(p_uid);
begin
  if not private.has_current_agreements(v_uid) then
    raise exception using errcode = 'P0001', message = 'agreement_required';
  end if;
  if p_require_profile and not exists (
    select 1 from public.profiles as p where p.user_id = v_uid
  ) then
    raise exception using errcode = 'P0001', message = 'profile_required';
  end if;
  return v_uid;
end;
$function$;

CREATE OR REPLACE FUNCTION private.require_user_read()
  RETURNS uuid
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.require_user_read_of(auth.uid());
$function$;

CREATE OR REPLACE FUNCTION private.require_user_read_of (
  p_uid uuid
)
  RETURNS uuid
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if p_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if not exists (
    select 1 from public.users as u
    where u.id = p_uid and u.status = 'active' and u.role = 'user'
  ) then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  return p_uid;
end;
$function$;

CREATE OR REPLACE FUNCTION public.add_event_photo (
  p_host_id             uuid,
  p_event_id            uuid,
  p_photo_id            uuid,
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
    p_host_id, p_event_id, p_photo_id, p_byte_size, p_width, p_height,
    p_thumbnail_byte_size, p_thumbnail_width, p_thumbnail_height, p_consent_confirmed
  );
$function$;

REVOKE ALL ON FUNCTION "public"."add_event_photo"(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean) FROM PUBLIC, "anon", "authenticated";

REVOKE ALL ON FUNCTION "private"."add_event_photo"(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."add_event_photo"(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean) TO "service_role";

REVOKE ALL ON FUNCTION "private"."require_member"(boolean) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."require_member_of"(uuid, boolean) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."require_user_read"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."require_user_read_of"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "public"."add_event_photo"(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."add_event_photo"(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."add_event_photo"(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean) TO "service_role";
