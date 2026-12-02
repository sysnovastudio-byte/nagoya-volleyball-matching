SET local check_function_bodies = off;

ALTER TABLE "public"."event_locations"
  DROP CONSTRAINT "event_locations_address_check";

ALTER TABLE "public"."events"
  DROP CONSTRAINT "events_title_check";

ALTER TABLE "public"."messages"
  DROP CONSTRAINT "messages_body_check";

ALTER TABLE "public"."profiles"
  DROP CONSTRAINT "profiles_nickname_check";

CREATE OR REPLACE FUNCTION private.has_visible_text (
  p_value text
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select private.remove_invisible_chars(p_value) <> '';
$function$;

CREATE OR REPLACE FUNCTION private.is_confusing_nickname (
  p_nickname text
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select
    exists (
      select 1
      from unnest(array['運営', '管理者', '管理人', '事務局', '公式', '退会したユーザー']) as w (word)
      where strpos(private.normalize_nickname(p_nickname), private.normalize_nickname(w.word)) > 0
    )
    or private.normalize_nickname(p_nickname) = any (
      array['admin', 'administrator', 'official', 'staff', 'support', 'moderator']
    );
$function$;

CREATE OR REPLACE FUNCTION private.normalize_nickname (
  p_nickname text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select private.remove_invisible_chars(lower(normalize(p_nickname, nfkc)));
$function$;

CREATE OR REPLACE FUNCTION private.remove_invisible_chars (
  p_value text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select regexp_replace(
    p_value,
    '[\U00000001-\U00000020\U0000007F-\U000000A0\U00001680\U0000180E\U00002000-\U0000200F\U00002028-\U0000202F\U0000205F-\U0000206F\U00003000\U0000FEFF]',
    '',
    'g'
  );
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

  if private.is_confusing_nickname(p_nickname) then
    raise exception using errcode = 'P0001', message = 'confusing_nickname';
  end if;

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

ALTER TABLE "public"."event_locations"
  ADD CONSTRAINT "event_locations_address_check" CHECK (((char_length(address) <= 200) AND (address !~ '[\r\n]'::text)));

ALTER TABLE "public"."events"
  ADD CONSTRAINT "events_title_check" CHECK (((char_length(title) <= 50) AND (title !~ '[\r\n]'::text)));

ALTER TABLE "public"."messages"
  ADD CONSTRAINT "messages_body_check" CHECK ((char_length(body) <= 1000));

ALTER TABLE "public"."profiles"
  ADD CONSTRAINT "profiles_nickname_check" CHECK (((char_length(nickname) >= 1) AND (char_length(nickname) <= 20) AND (nickname !~ '[\r\n]'::text)));

REVOKE ALL ON FUNCTION "private"."has_visible_text"(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."is_confusing_nickname"(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."normalize_nickname"(text) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."remove_invisible_chars"(text) FROM PUBLIC;

ALTER TABLE "public"."event_locations"
  ADD CONSTRAINT "event_locations_address_visible_check" CHECK (private.has_visible_text(address));

ALTER TABLE "public"."events"
  ADD CONSTRAINT "events_title_visible_check" CHECK (private.has_visible_text(title));

ALTER TABLE "public"."messages"
  ADD CONSTRAINT "messages_body_visible_check" CHECK (private.has_visible_text(body));

ALTER TABLE "public"."profiles"
  ADD CONSTRAINT "profiles_nickname_visible_check" CHECK (private.has_visible_text(nickname));
