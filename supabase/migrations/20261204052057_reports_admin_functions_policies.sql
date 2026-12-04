SET local check_function_bodies = off;

DROP FUNCTION "private"."notify_event"(uuid, text, uuid);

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
      e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), clock_timestamp()
    ),
    'cancels_on_hide', e.hidden_at is null and e.status = 'open' and clock_timestamp() < e.starts_at
  )
  from public.events as e
  left join public.profiles as p on p.user_id = e.host_id
  where e.id = p_event_id;
$function$;

CREATE OR REPLACE FUNCTION private.admin_get_event (
  p_event_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_admin();
  return private.admin_event_view(p_event_id);
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_get_report (
  p_report_id uuid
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
      'id', r.id,
      'kind', case when r.reported_user_id is not null then 'user'
                   when r.event_id is not null then 'event' else 'message' end,
      'reason', r.reason,
      'status', r.status,
      'created_at', r.created_at,
      'subject_nickname', p.nickname,
      'detail', r.detail,
      'snapshot', r.snapshot,
      'handled_at', r.handled_at,
      'resolution_note', r.resolution_note,
      'subject', jsonb_build_object(
        'user_id', u.id, 'nickname', p.nickname, 'status', private.admin_user_status(u.status)
      ),
      'event', case when r.event_id is not null then private.admin_event_view(r.event_id) end,
      'profile', case when r.reported_user_id is not null then private.admin_profile_view(r.reported_user_id) end
    )
    from private.reports as r
    join public.users as u on u.id = r.subject_user_id
    left join public.profiles as p on p.user_id = r.subject_user_id
    where r.id = p_report_id
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_get_reported_profile (
  p_report_id uuid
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
    select private.admin_profile_view(r.subject_user_id)
    from private.reports as r
    where r.id = p_report_id
  );
end;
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
        then private.suspension_impact(u.id, clock_timestamp()) end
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

  v_now := clock_timestamp();
  update public.events
  set hidden_at = v_now,
    status = case when status = 'open' and v_now < starts_at then 'cancelled' else status end,
    cancelled_at = case when status = 'open' and v_now < starts_at then v_now else cancelled_at end
  where id = v_event.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_list_reports (
  p_status text,
  p_limit  integer,
  p_offset integer
)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_admin();
  if (p_status is not null and p_status not in ('open', 'in_progress', 'resolved', 'dismissed'))
    or p_limit is null or p_limit not between 1 and 50 or p_offset is null or p_offset < 0
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  return jsonb_build_object(
    'open_count', (select count(*) from private.reports as r where r.status = 'open'),
    'reports', coalesce((
      select jsonb_agg(x.item order by x.created_at desc, x.id)
      from (
        select r.id, r.created_at, jsonb_build_object(
          'id', r.id,
          'kind', case when r.reported_user_id is not null then 'user'
                       when r.event_id is not null then 'event' else 'message' end,
          'reason', r.reason,
          'status', r.status,
          'created_at', r.created_at,
          'subject_nickname', p.nickname
        ) as item
        from private.reports as r
        left join public.profiles as p on p.user_id = r.subject_user_id
        where p_status is null or r.status = p_status
        order by r.created_at desc, r.id
        limit p_limit offset p_offset
      ) as x
    ), '[]'::jsonb)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_profile_view (
  p_user_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select jsonb_build_object('nickname', p.nickname, 'experience_level', p.experience_level, 'bio', p.bio)
  from public.profiles as p
  where p.user_id = p_user_id;
$function$;

CREATE OR REPLACE FUNCTION private.admin_search_users (
  p_nickname text
)
  RETURNS TABLE (
    user_id  uuid,
    nickname text,
    status   text
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_query text := private.normalize_nickname(p_nickname);
begin
  perform private.require_admin();
  if v_query is null or v_query = '' then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  return query
  select u.id, p.nickname, u.status
  from public.profiles as p
  join public.users as u on u.id = p.user_id
  where u.role = 'user' and u.status in ('active', 'suspended')
    and strpos(private.normalize_nickname(p.nickname), v_query) > 0
  order by p.nickname, u.id
  limit 20;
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
  where e.status = 'open' and e.hidden_at is null and clock_timestamp() < e.starts_at
    and (e.host_id = p_user_id or exists (
      select 1 from public.event_participants as ep
      where ep.event_id = e.id and ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    ))
  order by e.id
  for no key update;

  v_now := clock_timestamp();
  v_impact := private.suspension_impact(p_user_id, v_now);

  insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, reason_note, report_id)
  values (v_admin, p_user_id, 'suspend', p_reason_code, p_reason_note, p_report_id);
  update public.users set status = 'suspended' where id = p_user_id;

  for v_row in
    select ep.id, ep.status
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    where ep.user_id = p_user_id and ep.status in ('pending', 'approved')
      and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at
    order by ep.id
    for update of ep
  loop
    if v_row.status = 'approved' then
      update public.event_participants set status = 'cancelled', cancelled_at = v_now where id = v_row.id;
      perform private.notify_application(v_row.id, 'cancelled');
    else
      update public.event_participants set status = 'retracted', retracted_at = v_now where id = v_row.id;
    end if;
  end loop;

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

CREATE OR REPLACE FUNCTION private.admin_unsuspend_user (
  p_user_id     uuid,
  p_reason_note text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin uuid := private.require_admin();
  v_target public.users;
begin
  if p_reason_note is null or not private.is_valid_note(p_reason_note) then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into v_target from public.users as u where u.id = p_user_id for no key update;
  if not found or v_target.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'user_not_found';
  end if;
  if v_target.status <> 'suspended' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  insert into private.moderation_actions (admin_id, target_user_id, action, reason_note)
  values (v_admin, p_user_id, 'unsuspend', p_reason_note);
  update public.users set status = 'active' where id = p_user_id;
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
    handled_at = case when p_status in ('resolved', 'dismissed') then clock_timestamp() end,
    resolution_note = coalesce(p_note, resolution_note)
  where id = v_report.id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.admin_user_status (
  p_status text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case when p_status in ('withdrawing', 'withdrawn') then 'withdrawn' else p_status end;
$function$;

CREATE OR REPLACE FUNCTION private.check_report_change()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if new.status is distinct from old.status and (old.status, new.status) not in (
    ('open', 'in_progress'), ('open', 'dismissed'),
    ('in_progress', 'resolved'), ('in_progress', 'dismissed')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.check_user_role_change()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if tg_op = 'INSERT' then
    if new.role <> 'user' then
      raise exception using errcode = 'P0001', message = 'admin_not_allowed';
    end if;
    return new;
  end if;
  if new.role = 'admin' and old.role <> 'admin' and (
    new.status <> 'active'
    or not exists (
      select 1 from auth.mfa_factors as f
      where f.user_id = new.id and f.factor_type = 'totp' and f.status = 'verified'
    )
    or exists (select 1 from public.profiles as p where p.user_id = new.id)
    or exists (select 1 from public.events as e where e.host_id = new.id)
    or exists (select 1 from public.event_participants as ep where ep.user_id = new.id)
    or exists (select 1 from public.conversations as c where new.id in (c.host_id, c.inquirer_id))
    or exists (select 1 from private.reports as r where new.id in (r.reporter_id, r.subject_user_id))
    or exists (select 1 from public.blocks as b where new.id in (b.blocker_id, b.blocked_id))
  ) then
    raise exception using errcode = 'P0001', message = 'admin_not_allowed';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.is_report_reason (
  p_reason text
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select p_reason is not null and p_reason in (
    'harassment', 'solicitation', 'false_information', 'dating',
    'dangerous_or_illegal', 'personal_information', 'other'
  );
$function$;

CREATE OR REPLACE FUNCTION private.is_valid_note (
  p_note text
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select p_note is null or (private.has_visible_text(p_note) and char_length(p_note) <= 500);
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
    when 'submit_report' then 10
  end;
$function$;

CREATE OR REPLACE FUNCTION private.require_admin()
  RETURNS uuid
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if not exists (
    select 1 from public.users as u
    where u.id = v_uid and u.status = 'active' and u.role = 'admin'
  ) then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then
    raise exception using errcode = 'P0001', message = 'mfa_required';
  end if;
  return v_uid;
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
    where r.reporter_id = v_uid and r.created_at > clock_timestamp() - interval '24 hours'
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

CREATE OR REPLACE FUNCTION private.suspension_impact (
  p_user_id uuid,
  p_now     timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'cancelled_participations', count(*) filter (where ep.status = 'approved'),
    'retracted_applications', count(*) filter (where ep.status = 'pending'),
    'cancelled_events', (
      select count(*) from public.events as he
      where he.host_id = p_user_id and he.status = 'open' and he.hidden_at is null and p_now < he.starts_at
    )
  )
  from public.event_participants as ep
  join public.events as e on e.id = ep.event_id
  where ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    and e.status = 'open' and e.hidden_at is null and p_now < e.starts_at;
$function$;

CREATE OR REPLACE FUNCTION public.admin_get_event (
  p_event_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.admin_get_event(p_event_id);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_get_event"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_get_report (
  p_report_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.admin_get_report(p_report_id);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_get_report"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_get_reported_profile (
  p_report_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.admin_get_reported_profile(p_report_id);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_get_reported_profile"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_get_user (
  p_user_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.admin_get_user(p_user_id);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_get_user"(uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_hide_event (
  p_report_id   uuid,
  p_reason_code text,
  p_reason_note text DEFAULT NULL::text
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.admin_hide_event(p_report_id, p_reason_code, p_reason_note);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_hide_event"(uuid, text, text) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_list_reports (
  p_status text    DEFAULT NULL::text,
  p_limit  integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.admin_list_reports(p_status, p_limit, p_offset);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_list_reports"(text, integer, integer) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_search_users (
  p_nickname text
)
  RETURNS TABLE (
    user_id  uuid,
    nickname text,
    status   text
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.admin_search_users(p_nickname);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_search_users"(text) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_suspend_user (
  p_user_id     uuid,
  p_reason_code text,
  p_reason_note text,
  p_report_id   uuid DEFAULT NULL::uuid
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.admin_suspend_user(p_user_id, p_reason_code, p_reason_note, p_report_id);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_suspend_user"(uuid, text, text, uuid) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_unsuspend_user (
  p_user_id     uuid,
  p_reason_note text
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.admin_unsuspend_user(p_user_id, p_reason_note);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_unsuspend_user"(uuid, text) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.admin_update_report_status (
  p_report_id uuid,
  p_status    text,
  p_note      text DEFAULT NULL::text
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.admin_update_report_status(p_report_id, p_status, p_note);
$function$;

REVOKE ALL ON FUNCTION "public"."admin_update_report_status"(uuid, text, text) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.submit_report (
  p_kind      text,
  p_target_id uuid,
  p_reason    text,
  p_detail    text DEFAULT NULL::text
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.submit_report(p_kind, p_target_id, p_reason, p_detail);
$function$;

REVOKE ALL ON FUNCTION "public"."submit_report"(text, uuid, text, text) FROM PUBLIC, "anon", "service_role";

CREATE TRIGGER moderation_actions_append_only
  BEFORE DELETE OR UPDATE ON private.moderation_actions
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_update();

CREATE TRIGGER reports_immutable
  BEFORE UPDATE ON private.reports
  FOR EACH ROW
  EXECUTE FUNCTION
    private.forbid_immutable_columns('id', 'reporter_id', 'subject_user_id', 'reported_user_id', 'event_id', 'message_id', 'reason', 'detail', 'snapshot', 'snapshot_version',
    'created_at');

CREATE TRIGGER reports_status_change
  BEFORE UPDATE ON private.reports
  FOR EACH ROW
  EXECUTE FUNCTION private.check_report_change();

CREATE TRIGGER reports_updated_at
  BEFORE UPDATE ON private.reports
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE TRIGGER users_role_change
  BEFORE INSERT OR UPDATE OF ROLE ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION private.check_user_role_change();

REVOKE ALL ON FUNCTION "private"."admin_event_view"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."admin_get_event"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_get_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_get_report"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_get_report"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_get_reported_profile"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_get_reported_profile"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_get_user"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_get_user"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_hide_event"(uuid, text, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_hide_event"(uuid, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_list_reports"(text, integer, integer) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_list_reports"(text, integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_profile_view"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."admin_search_users"(text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_search_users"(text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_suspend_user"(uuid, text, text, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_suspend_user"(uuid, text, text, uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_unsuspend_user"(uuid, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_unsuspend_user"(uuid, text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_update_report_status"(uuid, text, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."admin_update_report_status"(uuid, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."admin_user_status"(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."check_report_change"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."check_user_role_change"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."is_report_reason"(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."is_valid_note"(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."notify_event"(uuid, text, bigint) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."require_admin"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."submit_report"(text, uuid, text, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."submit_report"(text, uuid, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."suspension_impact"(uuid, timestamp WITH time zone) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."admin_get_event"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_get_event"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_event"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_report"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_get_report"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_report"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_reported_profile"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_get_reported_profile"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_reported_profile"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_user"(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_get_user"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_get_user"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_hide_event"(uuid, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_hide_event"(uuid, text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_hide_event"(uuid, text, text) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_list_reports"(text, integer, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_list_reports"(text, integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_list_reports"(text, integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_search_users"(text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_search_users"(text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_search_users"(text) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_suspend_user"(uuid, text, text, uuid) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_suspend_user"(uuid, text, text, uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_suspend_user"(uuid, text, text, uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_unsuspend_user"(uuid, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_unsuspend_user"(uuid, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_unsuspend_user"(uuid, text) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_update_report_status"(uuid, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."admin_update_report_status"(uuid, text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_update_report_status"(uuid, text, text) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."submit_report"(text, uuid, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."submit_report"(text, uuid, text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."submit_report"(text, uuid, text, text) TO "postgres";
