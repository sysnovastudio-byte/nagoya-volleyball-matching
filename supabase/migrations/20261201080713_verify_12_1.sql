SET local check_function_bodies = off;

CREATE TABLE "private"."zz_verify_blocks" (
  "blocker_id" integer NOT NULL,
  "blocked_id" integer NOT NULL,
  CONSTRAINT "zz_verify_blocks_pkey" PRIMARY KEY (blocker_id, blocked_id)
);

ALTER TABLE "private"."zz_verify_blocks"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "private"."zz_verify_events" (
  "id"       integer NOT NULL,
  "host_id"  integer NOT NULL,
  "capacity" integer NOT NULL,
  CONSTRAINT "zz_verify_events_pkey" PRIMARY KEY (id)
);

ALTER TABLE "private"."zz_verify_events"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "private"."zz_verify_participants" (
  "id"       bigint  GENERATED ALWAYS AS IDENTITY NOT NULL,
  "event_id" integer NOT NULL,
  "user_id"  integer NOT NULL,
  "status"   text    NOT NULL,
  CONSTRAINT "zz_verify_participants_pkey" PRIMARY KEY (id),
  CONSTRAINT "zz_verify_participants_unique" UNIQUE (event_id, user_id)
);

ALTER TABLE "private"."zz_verify_participants"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "private"."zz_verify_users" (
  "id"     integer NOT NULL,
  "status" text    NOT NULL DEFAULT 'active'::text,
  CONSTRAINT "zz_verify_users_pkey" PRIMARY KEY (id)
);

ALTER TABLE "private"."zz_verify_users"
  ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION private.zz_verify_body()
  RETURNS text
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select 'ok:' || current_user;
$function$;

CREATE OR REPLACE FUNCTION private.zz_verify_reject_signup()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if new.raw_user_meta_data ->> 'zz_verify' = 'reject' then
    raise exception using
      errcode = 'P0001',
      message = 'zz_verify_rejected',
      detail = 'zz_verify：登録時のトリガーで拒否した';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.zz_verify_apply (
  p_user  integer,
  p_event integer
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_host integer;
begin
  select host_id into v_host from private.zz_verify_events where id = p_event;
  perform pg_advisory_xact_lock(hashtext('zz_apply'), p_user);
  perform 1 from private.zz_verify_users
    where id in (p_user, v_host) order by id for share;
  perform pg_sleep(random() * 0.03);
  perform 1 from private.zz_verify_events where id = p_event for no key update;
  if exists (select 1 from private.zz_verify_blocks
             where (blocker_id, blocked_id) in ((v_host, p_user), (p_user, v_host))) then
    return 'blocked';
  end if;
  insert into private.zz_verify_participants (event_id, user_id, status)
    values (p_event, p_user, 'pending')
    on conflict (event_id, user_id) do update set status = 'pending'
      where private.zz_verify_participants.status <> 'approved';
  return 'applied';
end;
$function$;

REVOKE ALL ON FUNCTION "public"."zz_verify_apply"(integer, integer) FROM PUBLIC, "authenticated", "service_role";

CREATE OR REPLACE FUNCTION public.zz_verify_approve (
  p_event integer,
  p_user  integer
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_host integer;
  v_approved integer;
  v_capacity integer;
begin
  select host_id into v_host from private.zz_verify_events where id = p_event;
  perform pg_advisory_xact_lock(hashtext('zz_approve'), v_host);
  perform 1 from private.zz_verify_users
    where id in (p_user, v_host) order by id for share;
  perform pg_sleep(random() * 0.03);
  select capacity into v_capacity from private.zz_verify_events
    where id = p_event for no key update;
  perform 1 from private.zz_verify_participants
    where event_id = p_event and user_id = p_user for update;
  select count(*) into v_approved from private.zz_verify_participants
    where event_id = p_event and status = 'approved';
  if v_approved >= v_capacity then
    return 'full';
  end if;
  update private.zz_verify_participants set status = 'approved'
    where event_id = p_event and user_id = p_user and status = 'pending';
  return 'approved';
end;
$function$;

REVOKE ALL ON FUNCTION "public"."zz_verify_approve"(integer, integer) FROM PUBLIC, "authenticated", "service_role";

CREATE OR REPLACE FUNCTION public.zz_verify_bad_order (
  p_user  integer,
  p_event integer
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_host integer;
begin
  select host_id into v_host from private.zz_verify_events where id = p_event;
  perform 1 from private.zz_verify_events where id = p_event for no key update;
  perform pg_sleep(random() * 0.03);
  perform 1 from private.zz_verify_users
    where id in (p_user, v_host) order by id for no key update;
  return 'bad_order';
end;
$function$;

REVOKE ALL ON FUNCTION "public"."zz_verify_bad_order"(integer, integer) FROM PUBLIC, "authenticated", "service_role";

CREATE OR REPLACE FUNCTION public.zz_verify_block (
  p_blocker integer,
  p_blocked integer
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform pg_advisory_xact_lock(hashtext('zz_block'), p_blocker);
  perform 1 from private.zz_verify_users
    where id in (p_blocker, p_blocked) order by id for no key update;
  perform pg_sleep(random() * 0.03);
  insert into private.zz_verify_blocks (blocker_id, blocked_id)
    values (p_blocker, p_blocked) on conflict do nothing;
  return 'blocked';
end;
$function$;

REVOKE ALL ON FUNCTION "public"."zz_verify_block"(integer, integer) FROM PUBLIC, "authenticated", "service_role";

CREATE OR REPLACE FUNCTION public.zz_verify_entry_definer()
  RETURNS text
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.zz_verify_body();
$function$;

CREATE OR REPLACE FUNCTION public.zz_verify_entry_invoker()
  RETURNS text
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.zz_verify_body();
$function$;

ALTER TABLE "private"."zz_verify_participants"
  ADD CONSTRAINT "zz_verify_participants_event_id_fkey" FOREIGN KEY (event_id) REFERENCES private.zz_verify_events(id);

ALTER TABLE "private"."zz_verify_blocks"
  ADD CONSTRAINT "zz_verify_blocks_blocked_id_fkey" FOREIGN KEY (blocked_id) REFERENCES private.zz_verify_users(id);

ALTER TABLE "private"."zz_verify_blocks"
  ADD CONSTRAINT "zz_verify_blocks_blocker_id_fkey" FOREIGN KEY (blocker_id) REFERENCES private.zz_verify_users(id);

ALTER TABLE "private"."zz_verify_events"
  ADD CONSTRAINT "zz_verify_events_host_id_fkey" FOREIGN KEY (host_id) REFERENCES private.zz_verify_users(id);

ALTER TABLE "private"."zz_verify_participants"
  ADD CONSTRAINT "zz_verify_participants_user_id_fkey" FOREIGN KEY (user_id) REFERENCES private.zz_verify_users(id);

CREATE TRIGGER zz_verify_reject_signup
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION private.zz_verify_reject_signup();

REVOKE ALL ON FUNCTION "private"."zz_verify_body"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."zz_verify_body"() TO "anon", "authenticated", "service_role";

REVOKE ALL ON FUNCTION "private"."zz_verify_reject_signup"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."zz_verify_apply"(integer, integer) TO "anon";

REVOKE ALL ON FUNCTION "public"."zz_verify_apply"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_apply"(integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_approve"(integer, integer) TO "anon";

REVOKE ALL ON FUNCTION "public"."zz_verify_approve"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_approve"(integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_bad_order"(integer, integer) TO "anon";

REVOKE ALL ON FUNCTION "public"."zz_verify_bad_order"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_bad_order"(integer, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_block"(integer, integer) TO "anon";

REVOKE ALL ON FUNCTION "public"."zz_verify_block"(integer, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_block"(integer, integer) TO "postgres";

REVOKE ALL ON FUNCTION "public"."zz_verify_entry_definer"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."zz_verify_entry_definer"() TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "public"."zz_verify_entry_definer"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_entry_definer"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_entry_definer"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."zz_verify_entry_invoker"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."zz_verify_entry_invoker"() TO "anon", "authenticated";

REVOKE ALL ON FUNCTION "public"."zz_verify_entry_invoker"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_entry_invoker"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."zz_verify_entry_invoker"() TO "service_role";
