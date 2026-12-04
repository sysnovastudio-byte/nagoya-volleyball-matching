SET local check_function_bodies = off;

DROP TRIGGER "reports_immutable" ON "private"."reports";

ALTER TABLE "private"."reports"
  ADD COLUMN "redacted_at" timestamp WITH time zone;

ALTER TABLE "private"."reports"
  ALTER COLUMN "snapshot" DROP NOT NULL;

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

CREATE OR REPLACE FUNCTION private.cancel_upcoming_participations (
  p_user_id uuid,
  p_now     timestamp with time zone
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_row record;
begin
  for v_row in
    select ep.id, ep.status
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    where ep.user_id = p_user_id and ep.status in ('pending', 'approved')
      and e.status = 'open' and e.hidden_at is null and p_now < e.starts_at
    order by ep.id
    for update of ep
  loop
    if v_row.status = 'approved' then
      update public.event_participants set status = 'cancelled', cancelled_at = p_now where id = v_row.id;
      perform private.notify_application(v_row.id, 'cancelled');
    else
      update public.event_participants set status = 'retracted', retracted_at = p_now where id = v_row.id;
    end if;
  end loop;
end;
$function$;

CREATE OR REPLACE FUNCTION private.check_report_change()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if old.redacted_at is not null and new.redacted_at is distinct from old.redacted_at
    or ((new.snapshot is distinct from old.snapshot or new.detail is distinct from old.detail)
      and not (old.redacted_at is null and new.redacted_at is not null))
  then
    raise exception using errcode = 'P0001', message = 'immutable_column';
  end if;
  if new.status is distinct from old.status and (old.status, new.status) not in (
    ('open', 'in_progress'), ('open', 'dismissed'),
    ('in_progress', 'resolved'), ('in_progress', 'dismissed')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.delete_unverified_users()
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_id uuid;
  v_deleted integer := 0;
  v_skipped integer := 0;
begin
  for v_id in
    select au.id from auth.users as au
    join public.users as u on u.id = au.id
    where au.email_confirmed_at is null and au.created_at < now() - interval '30 days'
      and u.role = 'user' and u.status = 'active'
    order by au.id
  loop
    perform 1 from auth.users as au
    where au.id = v_id and au.email_confirmed_at is null and au.created_at < now() - interval '30 days'
    for update;
    if not found then
      continue;
    end if;
    begin
      delete from private.user_birthdates where user_id = v_id;
      delete from private.user_agreements where user_id = v_id;
      delete from public.users where id = v_id;
      delete from auth.users where id = v_id;
      v_deleted := v_deleted + 1;
    exception
      when foreign_key_violation then
        v_skipped := v_skipped + 1;
    end;
  end loop;
  return jsonb_build_object('deleted', v_deleted, 'skipped', v_skipped);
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
  update public.users set status = 'withdrawn', withdrawn_at = clock_timestamp() where id = p_user_id;
end;
$function$;

CREATE OR REPLACE FUNCTION private.list_orphan_photo_files (
  p_user_id uuid
)
  RETURNS SETOF text
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select o.name
  from storage.objects as o
  where o.bucket_id = 'event-photos'
    and not exists (
      select 1 from public.event_photos as p where o.name in (p.storage_path, p.thumbnail_path)
    )
    and case
      when p_user_id is null then o.created_at < now() - interval '1 hour'
      else exists (
        select 1 from public.events as e
        join public.users as u on u.id = e.host_id
        where e.host_id = p_user_id and u.status in ('withdrawing', 'withdrawn')
          and e.id::text = split_part(o.name, '/', 1)
      )
    end
  order by o.name
  limit 1000;
$function$;

CREATE OR REPLACE FUNCTION private.list_stalled_withdrawals()
  RETURNS TABLE (
    user_id                 uuid,
    withdrawal_requested_at timestamp with time zone
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select u.id, u.withdrawal_requested_at
  from public.users as u
  where u.status = 'withdrawing'
  order by u.withdrawal_requested_at, u.id;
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

  return jsonb_build_object(
    'notifications', v_notifications, 'reports', v_reports, 'hidden_event_photos', v_photos
  );
end;
$function$;

CREATE OR REPLACE FUNCTION private.request_withdrawal (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.withdraw_user(p_user_id, false);
$function$;

CREATE OR REPLACE FUNCTION private.start_withdrawal_by_operator (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.withdraw_user(p_user_id, true);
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
    where e.host_id = p_user_id and e.status = 'open' and e.hidden_at is null and clock_timestamp() < e.starts_at
  ) then
    raise exception using errcode = 'P0001', message = 'hosting_upcoming_events';
  end if;

  -- 参加・応募している開催前の募集を ID 順にロックする（5-0）
  perform 1 from public.events as e
  where e.status = 'open' and e.hidden_at is null and clock_timestamp() < e.starts_at
    and exists (
      select 1 from public.event_participants as ep
      where ep.event_id = e.id and ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    )
  order by e.id
  for no key update;

  v_now := clock_timestamp();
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

CREATE OR REPLACE FUNCTION public.delete_unverified_users()
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.delete_unverified_users();
$function$;

REVOKE ALL ON FUNCTION "public"."delete_unverified_users"() FROM PUBLIC, "anon", "authenticated";

CREATE OR REPLACE FUNCTION public.finalize_withdrawal (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.finalize_withdrawal(p_user_id);
$function$;

REVOKE ALL ON FUNCTION "public"."finalize_withdrawal"(uuid) FROM PUBLIC, "anon", "authenticated";

CREATE OR REPLACE FUNCTION public.list_orphan_photo_files (
  p_user_id uuid DEFAULT NULL::uuid
)
  RETURNS SETOF text
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.list_orphan_photo_files(p_user_id);
$function$;

REVOKE ALL ON FUNCTION "public"."list_orphan_photo_files"(uuid) FROM PUBLIC, "anon", "authenticated";

CREATE OR REPLACE FUNCTION public.list_stalled_withdrawals()
  RETURNS TABLE (
    user_id                 uuid,
    withdrawal_requested_at timestamp with time zone
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.list_stalled_withdrawals();
$function$;

REVOKE ALL ON FUNCTION "public"."list_stalled_withdrawals"() FROM PUBLIC, "anon", "authenticated";

CREATE OR REPLACE FUNCTION public.purge_expired()
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.purge_expired();
$function$;

REVOKE ALL ON FUNCTION "public"."purge_expired"() FROM PUBLIC, "anon", "authenticated";

CREATE OR REPLACE FUNCTION public.request_withdrawal (
  p_user_id uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.request_withdrawal(p_user_id);
$function$;

REVOKE ALL ON FUNCTION "public"."request_withdrawal"(uuid) FROM PUBLIC, "anon", "authenticated";

ALTER TABLE "private"."reports"
  ADD CONSTRAINT "reports_redacted_check" CHECK (
CASE
    WHEN (redacted_at IS NULL) THEN (snapshot IS NOT NULL)
    ELSE ((snapshot IS NULL) AND (detail IS NULL) AND (resolution_note IS NULL) AND (handled_at IS NOT NULL))
END);

CREATE INDEX reports_handled_redact_idx ON private.reports USING btree (handled_at)
  WHERE (redacted_at IS NULL);

CREATE TRIGGER reports_immutable
  BEFORE UPDATE ON private.reports
  FOR EACH ROW
  EXECUTE FUNCTION
    private.forbid_immutable_columns('id', 'reporter_id', 'subject_user_id', 'reported_user_id', 'event_id', 'message_id', 'reason', 'snapshot_version', 'created_at');

REVOKE ALL ON FUNCTION "private"."cancel_upcoming_participations"(uuid, timestamp WITH time zone) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."delete_unverified_users"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."delete_unverified_users"() TO "service_role";

REVOKE ALL ON FUNCTION "private"."finalize_withdrawal"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."finalize_withdrawal"(uuid) TO "service_role";

REVOKE ALL ON FUNCTION "private"."list_orphan_photo_files"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."list_orphan_photo_files"(uuid) TO "service_role";

REVOKE ALL ON FUNCTION "private"."list_stalled_withdrawals"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."list_stalled_withdrawals"() TO "service_role";

REVOKE ALL ON FUNCTION "private"."purge_expired"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."purge_expired"() TO "service_role";

REVOKE ALL ON FUNCTION "private"."request_withdrawal"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."request_withdrawal"(uuid) TO "service_role";

REVOKE ALL ON FUNCTION "private"."start_withdrawal_by_operator"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."withdraw_user"(uuid, boolean) FROM PUBLIC;

REVOKE ALL ON FUNCTION "public"."delete_unverified_users"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."delete_unverified_users"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."delete_unverified_users"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."finalize_withdrawal"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."finalize_withdrawal"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."finalize_withdrawal"(uuid) TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_orphan_photo_files"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_orphan_photo_files"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_orphan_photo_files"(uuid) TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_stalled_withdrawals"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_stalled_withdrawals"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_stalled_withdrawals"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."purge_expired"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."purge_expired"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."purge_expired"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."request_withdrawal"(uuid) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."request_withdrawal"(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."request_withdrawal"(uuid) TO "service_role";
