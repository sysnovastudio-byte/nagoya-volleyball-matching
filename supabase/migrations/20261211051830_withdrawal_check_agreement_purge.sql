SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.get_withdrawal_check()
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := auth.uid();
  v_user public.users;
  v_now timestamptz := private.clock_now();
  v_events jsonb;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  select * into v_user from public.users as u where u.id = v_uid;
  if not found or v_user.status not in ('active', 'suspended') then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if v_user.role <> 'user' then
    return jsonb_build_object('status', 'unavailable', 'reason', 'admin');
  end if;
  if v_user.status = 'suspended' then
    return jsonb_build_object('status', 'unavailable', 'reason', 'suspended');
  end if;

  select jsonb_agg(
    jsonb_build_object('id', e.id, 'title', e.title, 'starts_at', e.starts_at, 'ends_at', e.ends_at)
    order by e.starts_at, e.id
  )
  into v_events
  from public.events as e
  where e.host_id = v_uid and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at;
  if v_events is not null then
    return jsonb_build_object('status', 'hosting_upcoming', 'events', v_events);
  end if;

  return (
    select jsonb_build_object(
      'status', 'available',
      'approved_participations', count(*) filter (where ep.status = 'approved'),
      'pending_applications', count(*) filter (where ep.status = 'pending')
    )
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    where ep.user_id = v_uid and ep.status in ('pending', 'approved')
      and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.purge_expired()
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_notifications integer;
  v_reports integer;
  v_photos integer;
  v_agreements integer;
begin
  delete from public.notifications where created_at < now() - interval '90 days';
  get diagnostics v_notifications = row_count;

  update private.reports
  set snapshot = null, detail = null, resolution_note = null, redacted_at = now()
  where redacted_at is null and handled_at < now() - interval '1 year';
  get diagnostics v_reports = row_count;

  delete from public.event_photos as p
    using public.events as e
    where e.id = p.event_id and e.hidden_at < now() - interval '1 year';
  get diagnostics v_photos = row_count;

  delete from private.user_agreements as a
    using public.users as u
    where u.id = a.user_id and u.status = 'withdrawn' and u.withdrawn_at < now() - interval '1 year';
  get diagnostics v_agreements = row_count;

  return jsonb_build_object(
    'notifications', v_notifications, 'reports', v_reports, 'hidden_event_photos', v_photos,
    'agreements', v_agreements
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.get_withdrawal_check()
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.get_withdrawal_check();
$function$;

REVOKE ALL ON FUNCTION "public"."get_withdrawal_check"() FROM PUBLIC, "anon", "service_role";

REVOKE ALL ON FUNCTION "private"."get_withdrawal_check"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_withdrawal_check"() TO "authenticated";

REVOKE ALL ON FUNCTION "private"."get_withdrawal_check"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "private"."get_withdrawal_check"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_withdrawal_check"() TO "authenticated";

REVOKE ALL ON FUNCTION "public"."get_withdrawal_check"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_withdrawal_check"() TO "postgres";
