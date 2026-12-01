SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.age_group_at (
  p_birthdate date,
  p_at        timestamp with time zone
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select case
    when a < 20 then null
    when a < 30 then '20s'
    when a < 40 then '30s'
    when a < 50 then '40s'
    when a < 60 then '50s'
    else '60s_plus'
  end
  from (select private.age_on(p_birthdate, private.jst_date(p_at)) as a) as x;
$function$;

CREATE OR REPLACE FUNCTION private.age_group_of (
  p_birthdate date
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select private.age_group_at(p_birthdate, now());
$function$;

CREATE OR REPLACE FUNCTION private.age_on (
  p_birthdate date,
  p_on        date
)
  RETURNS integer
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select extract(year from age(p_on::timestamp, p_birthdate::timestamp))::integer;
$function$;

CREATE OR REPLACE FUNCTION private.check_user_status_change()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if new.status is distinct from old.status then
    if not (
      (old.status = 'active' and new.status in ('suspended', 'withdrawing'))
      or (old.status = 'suspended' and new.status in ('active', 'withdrawing'))
      or (old.status = 'withdrawing' and new.status = 'withdrawn')
    ) then
      raise exception using errcode = 'P0001', message = 'invalid_status_change';
    end if;
    new.status_changed_at := now();
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.current_document_versions()
  RETURNS TABLE (
    document text,
    version  text
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select d.document, max(d.version)
  from (
    values
      ('terms', '2026-12-01'),
      ('privacy', '2026-12-01'),
      ('message_review', '2026-12-01')
  ) as d (document, version)
  where d.version::date <= private.jst_date(now())
  group by d.document;
$function$;

CREATE OR REPLACE FUNCTION private.forbid_immutable_columns()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_old jsonb := to_jsonb(old);
  v_new jsonb := to_jsonb(new);
  v_col text;
begin
  foreach v_col in array tg_argv loop
    if (v_old -> v_col) is distinct from (v_new -> v_col) then
      raise exception using errcode = 'P0001', message = 'immutable_column';
    end if;
  end loop;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.forbid_update()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  raise exception using errcode = 'P0001', message = 'update_not_allowed';
end;
$function$;

CREATE OR REPLACE FUNCTION private.get_profiles (
  p_user_ids uuid[]
)
  RETURNS TABLE (
    user_id          uuid,
    nickname         text,
    experience_level text,
    bio              text,
    gender           text,
    age_group        text,
    is_withdrawn     boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_user_read();
  if p_user_ids is null or cardinality(p_user_ids) = 0 then
    return;
  end if;
  if cardinality(p_user_ids) > 50 then
    raise exception using errcode = 'P0001', message = 'too_many_ids';
  end if;
  return query
    select
      u.id,
      p.nickname,
      p.experience_level,
      p.bio,
      p.gender,
      private.age_group_of(b.birthdate),
      u.status in ('withdrawing', 'withdrawn')
    from public.users as u
    left join public.profiles as p on p.user_id = u.id
    left join private.user_birthdates as b on b.user_id = u.id
    where u.id = any (p_user_ids);
end;
$function$;

CREATE OR REPLACE FUNCTION private.handle_new_user()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_birth_text text;
  v_birthdate date;
  v_agreements jsonb;
  v_doc record;
  v_given text;
begin
  -- 生年月日
  if jsonb_typeof(v_meta -> 'birthdate') is distinct from 'string' then
    raise exception using errcode = 'P0001', message = 'signup_birthdate_invalid';
  end if;
  v_birth_text := v_meta ->> 'birthdate';
  if v_birth_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise exception using errcode = 'P0001', message = 'signup_birthdate_invalid';
  end if;
  begin
    v_birthdate := v_birth_text::date;
  exception when others then
    raise exception using errcode = 'P0001', message = 'signup_birthdate_invalid';
  end;
  -- 2月30日などが繰り上がって通らないよう、元の文字列と同じかを確かめる
  if to_char(v_birthdate, 'YYYY-MM-DD') <> v_birth_text or v_birthdate < date '1900-01-01' then
    raise exception using errcode = 'P0001', message = 'signup_birthdate_invalid';
  end if;
  if private.age_on(v_birthdate, private.jst_date(now())) < 20 then
    raise exception using errcode = 'P0001', message = 'signup_underage';
  end if;

  -- 同意した版（現在の版のすべてがそろうこと）
  v_agreements := v_meta -> 'agreements';
  if jsonb_typeof(v_agreements) is distinct from 'object' then
    raise exception using errcode = 'P0001', message = 'signup_agreement_required';
  end if;
  for v_doc in select c.document, c.version from private.current_document_versions() as c loop
    if jsonb_typeof(v_agreements -> v_doc.document) is distinct from 'string' then
      raise exception using errcode = 'P0001', message = 'signup_agreement_required';
    end if;
    v_given := v_agreements ->> v_doc.document;
    if v_given <> v_doc.version then
      raise exception using errcode = 'P0001', message = 'signup_agreement_outdated';
    end if;
  end loop;

  -- 記録（同じトランザクション）
  insert into public.users (id) values (new.id);
  insert into private.user_birthdates (user_id, birthdate) values (new.id, v_birthdate);
  insert into private.user_agreements (user_id, document, version)
    select new.id, c.document, c.version from private.current_document_versions() as c;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.has_current_agreements (
  p_user_id uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select not exists (
    select 1
    from private.current_document_versions() as c
    where not exists (
      select 1
      from private.user_agreements as a
      where a.user_id = p_user_id
        and a.document = c.document
        and a.version = c.version
    )
  );
$function$;

CREATE OR REPLACE FUNCTION private.is_active_user()
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1
    from public.users as u
    where u.id = (select auth.uid())
      and u.status = 'active'
  );
$function$;

CREATE OR REPLACE FUNCTION private.jst_date (
  p_at timestamp with time zone
)
  RETURNS date
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select (p_at at time zone 'Asia/Tokyo')::date;
$function$;

CREATE OR REPLACE FUNCTION private.require_member (
  p_require_profile boolean DEFAULT true
)
  RETURNS uuid
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_uid uuid := private.require_user_read();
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
    where u.id = v_uid and u.status = 'active' and u.role = 'user'
  ) then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  return v_uid;
end;
$function$;

CREATE OR REPLACE FUNCTION private.save_profile (
  p_nickname         text,
  p_experience_level text,
  p_bio              text,
  p_gender           text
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
  -- 5-0 の順序：users を先にロックする
  perform 1 from public.users as u where u.id = v_uid for share;
  perform private.require_member(false);

  begin
    insert into public.profiles (user_id, nickname, experience_level, bio, gender)
    values (v_uid, p_nickname, p_experience_level, p_bio, p_gender)
    on conflict on constraint profiles_pkey do update
      set nickname = excluded.nickname,
          experience_level = excluded.experience_level,
          bio = excluded.bio,
          gender = excluded.gender;
  exception
    when check_violation or not_null_violation then
      raise exception using errcode = 'P0001', message = 'invalid_profile';
  end;
end;
$function$;

CREATE OR REPLACE FUNCTION private.set_updated_at()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  new.updated_at := now();
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.get_profiles (
  p_user_ids uuid[]
)
  RETURNS TABLE (
    user_id          uuid,
    nickname         text,
    experience_level text,
    bio              text,
    gender           text,
    age_group        text,
    is_withdrawn     boolean
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select * from private.get_profiles(p_user_ids);
$function$;

REVOKE ALL ON FUNCTION "public"."get_profiles"(uuid[]) FROM PUBLIC, "anon", "service_role";

CREATE OR REPLACE FUNCTION public.save_profile (
  p_nickname         text,
  p_experience_level text,
  p_bio              text DEFAULT NULL::text,
  p_gender           text DEFAULT NULL::text
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select private.save_profile(p_nickname, p_experience_level, p_bio, p_gender);
$function$;

REVOKE ALL ON FUNCTION "public"."save_profile"(text, text, text, text) FROM PUBLIC, "anon", "service_role";

CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION private.handle_new_user();

CREATE TRIGGER user_agreements_no_update
  BEFORE UPDATE ON private.user_agreements
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_update();

CREATE TRIGGER user_birthdates_immutable
  BEFORE UPDATE ON private.user_birthdates
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('user_id', 'created_at');

CREATE TRIGGER user_birthdates_updated_at
  BEFORE UPDATE ON private.user_birthdates
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE TRIGGER profiles_immutable
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('user_id', 'created_at');

CREATE TRIGGER profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE TRIGGER users_immutable
  BEFORE UPDATE ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION private.forbid_immutable_columns('id', 'created_at');

CREATE TRIGGER users_status_change
  BEFORE UPDATE ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION private.check_user_status_change();

CREATE TRIGGER users_updated_at
  BEFORE UPDATE ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION private.set_updated_at();

CREATE POLICY "profiles_select_own" ON "public"."profiles"
  FOR SELECT
  TO "authenticated"
  USING (((user_id = ( SELECT auth.uid() AS uid)) AND ( SELECT private.is_active_user() AS is_active_user)));

CREATE POLICY "users_select_own" ON "public"."users"
  FOR SELECT
  TO "authenticated"
  USING ((id = ( SELECT auth.uid() AS uid)));

REVOKE ALL ON FUNCTION "private"."age_group_at"(date, timestamp WITH time zone) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."age_group_of"(date) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."age_on"(date, date) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."check_user_status_change"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."current_document_versions"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."forbid_immutable_columns"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."forbid_update"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."get_profiles"(uuid[]) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."get_profiles"(uuid[]) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."handle_new_user"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."has_current_agreements"(uuid) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."is_active_user"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."is_active_user"() TO "authenticated";

REVOKE ALL ON FUNCTION "private"."jst_date"(timestamp WITH time zone) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."require_member"(boolean) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."require_user_read"() FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."save_profile"(text, text, text, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."save_profile"(text, text, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."set_updated_at"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."get_profiles"(uuid[]) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."get_profiles"(uuid[]) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_profiles"(uuid[]) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."save_profile"(text, text, text, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."save_profile"(text, text, text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."save_profile"(text, text, text, text) TO "postgres";

REVOKE ALL ON SCHEMA "private" FROM "anon";

GRANT USAGE ON SCHEMA "private" TO "anon";

REVOKE ALL ON SCHEMA "private" FROM "authenticated";

GRANT USAGE ON SCHEMA "private" TO "authenticated";

REVOKE ALL ON SCHEMA "private" FROM "service_role";

GRANT USAGE ON SCHEMA "private" TO "service_role";

REVOKE ALL ON TABLE "public"."profiles" FROM "authenticated";

GRANT SELECT ON TABLE "public"."profiles" TO "authenticated";

REVOKE ALL ON TABLE "public"."users" FROM "authenticated";

GRANT SELECT ON TABLE "public"."users" TO "authenticated";
