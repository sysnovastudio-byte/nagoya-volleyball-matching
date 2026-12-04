SET local check_function_bodies = off;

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
  if v_event.status = 'cancelled' or private.clock_now() >= v_event.starts_at then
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
      p_thumbnail_height, private.clock_now()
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

CREATE OR REPLACE FUNCTION private.admin_event_view (
  p_event_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'id', e.id,
    'title', e.title,
    'starts_at', e.starts_at,
    'ends_at', e.ends_at,
    'description', e.description,
    'host_nickname', p.nickname,
    'state', private.event_state(
      e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), private.clock_now()
    ),
    'cancels_on_hide', e.hidden_at is null and e.status = 'open' and private.clock_now() < e.starts_at
  )
  from public.events as e
  left join public.profiles as p on p.user_id = e.host_id
  where e.id = p_event_id;
$function$;

CREATE OR REPLACE FUNCTION private.admin_get_user (
  p_user_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_admin();
  return (
    select jsonb_build_object(
      'user_id', u.id,
      'nickname', p.nickname,
      'status', private.admin_user_status(u.status),
      'actions', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', ma.id,
          'action', ma.action,
          'reason_code', ma.reason_code,
          'reason_note', ma.reason_note,
          'created_at', ma.created_at,
          'event_title', e.title
        ) order by ma.id desc)
        from private.moderation_actions as ma
        left join public.events as e on e.id = ma.event_id
        where ma.target_user_id = u.id
      ), '[]'::jsonb),
      'suspension_impact', case when u.status = 'active'
        then private.suspension_impact(u.id, private.clock_now()) end
    )
    from public.users as u
    left join public.profiles as p on p.user_id = u.id
    where u.id = p_user_id and u.role = 'user'
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_hide_event (
  p_report_id   uuid,
  p_reason_code text,
  p_reason_note text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin uuid := private.require_admin();
  v_event_id uuid;
  v_event public.events;
  v_action bigint;
  v_now timestamptz;
begin
  if not private.is_report_reason(p_reason_code) or not private.is_valid_note(p_reason_note) then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select r.event_id into v_event_id from private.reports as r where r.id = p_report_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'report_not_found';
  end if;
  if v_event_id is null then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into strict v_event from public.events as e where e.id = v_event_id for no key update;
  if v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, reason_note, event_id, report_id)
  values (v_admin, v_event.host_id, 'hide_event', p_reason_code, p_reason_note, v_event.id, p_report_id)
  returning id into v_action;

  perform private.notify_event(v_event.id, 'hidden', v_action);

  v_now := private.clock_now();
  update public.events
  set hidden_at = v_now,
    status = case when status = 'open' and v_now < starts_at then 'cancelled' else status end,
    cancelled_at = case when status = 'open' and v_now < starts_at then v_now else cancelled_at end
  where id = v_event.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_suspend_user (
  p_user_id     uuid,
  p_reason_code text,
  p_reason_note text,
  p_report_id   uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin uuid := private.require_admin();
  v_target public.users;
  v_now timestamptz;
  v_impact jsonb;
  v_row record;
begin
  if not private.is_report_reason(p_reason_code) or p_reason_note is null
    or not private.is_valid_note(p_reason_note)
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;
  if p_report_id is not null and not exists (
    select 1 from private.reports as r where r.id = p_report_id and r.subject_user_id = p_user_id
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into v_target from public.users as u where u.id = p_user_id for no key update;
  if not found or v_target.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'user_not_found';
  end if;
  if v_target.status <> 'active' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  -- 影響のある募集（主催する募集と、参加・申請している募集）を ID 順にロックする
  perform 1 from public.events as e
  where e.status = 'open' and e.hidden_at is null and private.clock_now() < e.starts_at
    and (e.host_id = p_user_id or exists (
      select 1 from public.event_participants as ep
      where ep.event_id = e.id and ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    ))
  order by e.id
  for no key update;

  v_now := private.clock_now();
  v_impact := private.suspension_impact(p_user_id, v_now);

  insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, reason_note, report_id)
  values (v_admin, p_user_id, 'suspend', p_reason_code, p_reason_note, p_report_id);
  update public.users set status = 'suspended' where id = p_user_id;

  perform private.cancel_upcoming_participations(p_user_id, v_now);

  for v_row in
    select e.id
    from public.events as e
    where e.host_id = p_user_id and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at
    order by e.id
  loop
    insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, event_id, report_id)
    values (v_admin, p_user_id, 'cancel_event_by_suspension', p_reason_code, v_row.id, p_report_id);
    update public.events set status = 'cancelled', cancelled_at = v_now where id = v_row.id;
    perform private.notify_event(v_row.id, 'cancelled', null);
  end loop;

  return v_impact;
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_update_report_status (
  p_report_id uuid,
  p_status    text,
  p_note      text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin uuid := private.require_admin();
  v_report private.reports;
begin
  if p_status is null or p_status not in ('in_progress', 'resolved', 'dismissed')
    or not private.is_valid_note(p_note)
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into v_report from private.reports as r where r.id = p_report_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'report_not_found';
  end if;
  if (v_report.status, p_status) not in (
    ('open', 'in_progress'), ('open', 'dismissed'), ('in_progress', 'resolved'), ('in_progress', 'dismissed')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update private.reports
  set status = p_status,
    handled_by = v_admin,
    handled_at = case when p_status in ('resolved', 'dismissed') then private.clock_now() end,
    resolution_note = coalesce(p_note, resolution_note)
  where id = v_report.id;
end;
$function$;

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

  v_now := private.clock_now();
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
    values (v_event.id, v_event.host_id, v_uid, v_attempts + 1, 'pending', private.clock_now())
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
end;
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

  v_now := private.clock_now();
  if v_event.status = 'cancelled' or v_now >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'not_cancellable';
  end if;

  update public.events
  set status = 'cancelled', cancelled_at = v_now
  where id = v_event.id;

  perform private.notify_event(v_event.id, 'cancelled', null);
end;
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
  v_now := private.clock_now();

  if v_app.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'cancelled', cancelled_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'cancelled');
end;
$function$;

CREATE OR REPLACE FUNCTION private.clock_now()
  RETURNS timestamp WITH time zone
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select case
    when session_user = 'postgres' and current_setting('test.now', true) <> ''
      then current_setting('test.now', true)::timestamptz
    else clock_timestamp()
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

  v_now := private.clock_now();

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

CREATE OR REPLACE FUNCTION private.finalize_withdrawal (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_user public.users;
begin
  select * into v_user from public.users as u where u.id = p_user_id for no key update;
  if not found or v_user.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if v_user.status = 'withdrawn' then
    return;
  end if;
  if v_user.status <> 'withdrawing' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;
  if exists (
    select 1 from storage.objects as o
    join public.events as e on e.id::text = split_part(o.name, '/', 1)
    where o.bucket_id = 'event-photos' and e.host_id = p_user_id
  ) then
    raise exception using errcode = 'P0001', message = 'photo_files_remain';
  end if;

  delete from auth.users where id = p_user_id;
  update public.users set status = 'withdrawn', withdrawn_at = private.clock_now() where id = p_user_id;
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

  v_now := private.clock_now();
  if not (v_event.hidden_at is not null or v_event.status = 'cancelled' or v_now > v_event.ends_at) then
    raise exception using errcode = 'P0001', message = 'not_hideable';
  end if;

  update public.events
  set hidden_by_host_at = v_now
  where id = v_event.id;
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
  v_now := private.clock_now();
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
  v_open := v_event.status <> 'cancelled' and private.clock_now() < v_event.starts_at;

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

  if v_event.hidden_at is not null or v_event.status = 'cancelled' or private.clock_now() >= v_event.starts_at then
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

  if v_event.status = 'cancelled' or private.clock_now() >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id
  for update;
  return v_app;
end;
$function$;

CREATE OR REPLACE FUNCTION private.notify_event (
  p_event_id  uuid,
  p_kind      text,
  p_action_id bigint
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
    if v_event.status = 'cancelled' or private.clock_now() >= v_event.ends_at then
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
  v_now := private.clock_now();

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
  v_now := private.clock_now();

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
  v_now := private.clock_now();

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
$function$;

CREATE OR REPLACE FUNCTION private.submit_report (
  p_kind      text,
  p_target_id uuid,
  p_reason    text,
  p_detail    text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_subject uuid;
  v_snapshot jsonb;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  perform private.lock_rate_limit('submit_report', v_uid);
  perform 1 from public.users as u where u.id = v_uid for share;
  perform private.require_user_read();

  if p_kind is null or p_kind not in ('user', 'event', 'message') or p_target_id is null
    or not private.is_report_reason(p_reason) or not private.is_valid_note(p_detail)
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  if (
    select count(*) from private.reports as r
    where r.reporter_id = v_uid and r.created_at > private.clock_now() - interval '24 hours'
  ) >= private.rate_limit_of('submit_report') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  if p_kind = 'user' then
    select p.user_id, jsonb_build_object('kind', 'user', 'nickname', p.nickname, 'bio', p.bio)
    into v_subject, v_snapshot
    from public.profiles as p
    join public.users as u on u.id = p.user_id
    where p.user_id = p_target_id and u.role = 'user';
  elsif p_kind = 'event' then
    select e.host_id, jsonb_build_object('kind', 'event', 'title', e.title, 'description', e.description)
    into v_subject, v_snapshot
    from public.events as e
    where e.id = p_target_id
      and private.can_view_event(e.id, e.host_id, e.status, e.hidden_at, e.ends_at, v_uid);
  else
    select m.sender_id, jsonb_build_object('kind', 'message', 'body', m.body)
    into v_subject, v_snapshot
    from public.messages as m
    join public.conversations as c on c.id = m.conversation_id
    where m.id = p_target_id and v_uid in (c.host_id, c.inquirer_id);
  end if;

  if v_subject is null or v_subject = v_uid then
    raise exception using errcode = 'P0001', message = 'report_target_not_found';
  end if;

  begin
    insert into private.reports (
      reporter_id, subject_user_id, reported_user_id, event_id, message_id,
      reason, detail, status, snapshot, snapshot_version
    )
    values (
      v_uid, v_subject,
      case when p_kind = 'user' then p_target_id end,
      case when p_kind = 'event' then p_target_id end,
      case when p_kind = 'message' then p_target_id end,
      p_reason, p_detail, 'open', v_snapshot, 1
    );
  exception
    when unique_violation then
      raise exception using errcode = 'P0001', message = 'already_reported';
  end;
end;
$function$;

CREATE OR REPLACE FUNCTION private.withdraw_user (
  p_user_id     uuid,
  p_by_operator boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_user public.users;
  v_now timestamptz;
begin
  select * into v_user from public.users as u where u.id = p_user_id for no key update;
  if not found or v_user.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if v_user.status in ('withdrawing', 'withdrawn') then
    return;
  end if;
  if v_user.status = 'suspended' and not p_by_operator then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;

  if exists (
    select 1 from public.events as e
    where e.host_id = p_user_id and e.status = 'open' and e.hidden_at is null and private.clock_now() < e.starts_at
  ) then
    raise exception using errcode = 'P0001', message = 'hosting_upcoming_events';
  end if;

  -- 参加・応募している開催前の募集を ID 順にロックする（5-0）
  perform 1 from public.events as e
  where e.status = 'open' and e.hidden_at is null and private.clock_now() < e.starts_at
    and exists (
      select 1 from public.event_participants as ep
      where ep.event_id = e.id and ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    )
  order by e.id
  for no key update;

  v_now := private.clock_now();
  perform private.cancel_upcoming_participations(p_user_id, v_now);

  delete from public.profiles where user_id = p_user_id;
  delete from public.notifications where user_id = p_user_id;
  delete from public.blocks where blocker_id = p_user_id;
  delete from public.event_locations as l
    using public.events as e
    where e.id = l.event_id and e.host_id = p_user_id;
  delete from public.event_photos where host_id = p_user_id;
  delete from private.user_birthdates where user_id = p_user_id;

  update public.users set status = 'withdrawing', withdrawal_requested_at = v_now where id = p_user_id;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."clock_now"() FROM PUBLIC;
