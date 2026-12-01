-- =====================================================================
-- 10_auth.sql：登録・利用者・プロフィール（docs/13 の PR 2：feat/AUTH-01-users-profiles）
--
-- 表：users・profiles（public）、user_agreements・user_birthdates（private）
-- 関数の形：入口（public、SECURITY INVOKER）＋処理本体（private、SECURITY DEFINER）（06の6-2）。
--   private には USAGE と本体の EXECUTE だけを与える（docs/13 の2-4 の B）【2026-12-01 ユーザーの決定】
-- =====================================================================


-- ---------------------------------------------------------------------
-- 年代（06の4-19・4-21）
-- 満年齢は日本時間の今日の日付で数え、誕生日の当日に1歳加える。
-- 2月29日生まれは、うるう年でない年は3月1日（PostgreSQL の age() と同じ）
-- ---------------------------------------------------------------------

-- 指定した日付での満年齢
create function private.age_on(p_birthdate date, p_on date)
  returns integer
  language sql
  immutable
  set search_path = ''
as $$
  select extract(year from age(p_on::timestamp, p_birthdate::timestamp))::integer;
$$;

revoke all on function private.age_on(date, date) from public, anon, authenticated, service_role;

-- 指定した日時（日本時間の日付）での年代。20歳未満は null（登録できないため、通常は無い）
create function private.age_group_at(p_birthdate date, p_at timestamptz)
  returns text
  language sql
  stable
  set search_path = ''
as $$
  select case
    when a < 20 then null
    when a < 30 then '20s'
    when a < 40 then '30s'
    when a < 50 then '40s'
    when a < 60 then '50s'
    else '60s_plus'
  end
  from (select private.age_on(p_birthdate, private.jst_date(p_at)) as a) as x;
$$;

revoke all on function private.age_group_at(date, timestamptz) from public, anon, authenticated, service_role;

-- 今の年代（06の4-21 の private.age_group_of）。プロフィールを返す関数から呼ぶ
create function private.age_group_of(p_birthdate date)
  returns text
  language sql
  stable
  set search_path = ''
as $$
  select private.age_group_at(p_birthdate, now());
$$;

revoke all on function private.age_group_of(date) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 登録時のトリガー（06の4-1。handle_new_user）
--
-- 登録の付加情報（raw_user_meta_data）から、生年月日と同意した規約等の版だけを1度読む：
--   { "birthdate": "YYYY-MM-DD",
--     "agreements": { "terms": "<版>", "privacy": "<版>", "message_review": "<版>" } }
-- ほかの鍵は読まない（認証の仕組みが加える鍵があるため、あっても拒否しない）。
-- 以後の判定では付加情報を使わない（本人が書き換えられるため）。role は常に user。
-- 拒否するときの例外はコードだけ（登録の応答の本文にそのまま出るため。06の12-1 の #2）：
--   signup_birthdate_invalid：生年月日がない・形が違う・ない日付・1900-01-01 より前
--   signup_underage：日本時間の今日の日付で20歳未満
--   signup_agreement_required：現在の版のどれかへの同意がない
--   signup_agreement_outdated：版が現在の版と違う（古い画面。再読み込みを促す）
-- ---------------------------------------------------------------------
create function private.handle_new_user()
  returns trigger
  language plpgsql
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.handle_new_user() from public, anon, authenticated, service_role;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function private.handle_new_user();


-- ---------------------------------------------------------------------
-- users のトリガー（06の4-1）
-- ---------------------------------------------------------------------

-- status の変化は active ⇄ suspended、active・suspended → withdrawing → withdrawn だけ。
-- 変えたときは status_changed_at を設定する
create function private.check_user_status_change()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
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
$$;

revoke all on function private.check_user_status_change() from public, anon, authenticated, service_role;

create trigger users_status_change
  before update on public.users
  for each row execute function private.check_user_status_change();

create trigger users_immutable
  before update on public.users
  for each row execute function private.forbid_immutable_columns('id', 'created_at');

create trigger users_updated_at
  before update on public.users
  for each row execute function private.set_updated_at();


-- ---------------------------------------------------------------------
-- profiles・user_birthdates・user_agreements のトリガー
-- ---------------------------------------------------------------------

create trigger profiles_immutable
  before update on public.profiles
  for each row execute function private.forbid_immutable_columns('user_id', 'created_at');

create trigger profiles_updated_at
  before update on public.profiles
  for each row execute function private.set_updated_at();

-- 生年月日は運営者だけが直す（06の4-21）。直したときに updated_at が変わる
create trigger user_birthdates_immutable
  before update on private.user_birthdates
  for each row execute function private.forbid_immutable_columns('user_id', 'created_at');

create trigger user_birthdates_updated_at
  before update on private.user_birthdates
  for each row execute function private.set_updated_at();

-- 同意の記録は追加だけ（06の4-17）
create trigger user_agreements_no_update
  before update on private.user_agreements
  for each row execute function private.forbid_update();


-- ---------------------------------------------------------------------
-- RLS のポリシー（06の6-4）
-- user_birthdates・user_agreements はポリシーを作らない（どのロールも直接読めない）
-- ---------------------------------------------------------------------

-- users：自分の行（停止中も可）
create policy users_select_own
  on public.users
  for select
  to authenticated
  using (id = (select auth.uid()));

-- profiles：自分の行（active のみ）。他人の分は get_profiles
create policy profiles_select_own
  on public.profiles
  for select
  to authenticated
  using (user_id = (select auth.uid()) and (select private.is_active_user()));


-- ---------------------------------------------------------------------
-- get_profiles（06の6-5）
-- ログイン済みの一般ユーザー（管理者は不可。06の6-3）。ID を指定し、1回50件まで。
-- 公開項目と、計算した年代と、退会したか（is_withdrawn）を返す。生年月日は返さない。
-- profiles の行がない人は、ニックネームなどを空にして返す。存在しない ID は返さない
-- ---------------------------------------------------------------------
create function private.get_profiles(p_user_ids uuid[])
  returns table (
    user_id uuid,
    nickname text,
    experience_level text,
    bio text,
    gender text,
    age_group text,
    is_withdrawn boolean
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.get_profiles(uuid[]) from public, anon, authenticated, service_role;
grant execute on function private.get_profiles(uuid[]) to authenticated;

create function public.get_profiles(p_user_ids uuid[])
  returns table (
    user_id uuid,
    nickname text,
    experience_level text,
    bio text,
    gender text,
    age_group text,
    is_withdrawn boolean
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.get_profiles(p_user_ids);
$$;

revoke all on function public.get_profiles(uuid[]) from public, anon, authenticated, service_role;
grant execute on function public.get_profiles(uuid[]) to authenticated;


-- ---------------------------------------------------------------------
-- 紛らわしいニックネーム（DB-21。06の11-1-3、11の3-3）【2026-11-26 承認、2026-11-27 語の決定】
-- 画面（frontend/src/features/profiles/profileRules.ts の CONFUSING_NICKNAME_WORDS・
-- normalizeNickname）と同じ語・同じ手順にする。変えるときは両方を直す。
-- - 比べる形：NFKC → 小文字 → 見えない文字を除く
-- - 日本語の語：含むものを拒否する。英字の語：名前全体が一致するものだけ拒否する
-- - 保存済みの名前は変えない（save_profile で保存するときだけ確かめる）
-- ---------------------------------------------------------------------
create function private.normalize_nickname(p_nickname text)
  returns text
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select private.remove_invisible_chars(lower(normalize(p_nickname, nfkc)));
$$;

revoke all on function private.normalize_nickname(text) from public, anon, authenticated, service_role;

create function private.is_confusing_nickname(p_nickname text)
  returns boolean
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select
    exists (
      select 1
      from unnest(array['運営', '管理者', '管理人', '事務局', '公式', '退会したユーザー']) as w (word)
      where strpos(private.normalize_nickname(p_nickname), private.normalize_nickname(w.word)) > 0
    )
    or private.normalize_nickname(p_nickname) = any (
      array['admin', 'administrator', 'official', 'staff', 'support', 'moderator']
    );
$$;

revoke all on function private.is_confusing_nickname(text) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- save_profile（06の6-5）
-- 本人だけ。共通の検証（profiles の行があることを除く）。users の行をロックしてから確かめ、
-- 退会の処理と同時に送られたプロフィールが残らないようにする（06の4-2）。
-- 年代は受け取らない。MVP の列（ニックネーム・経験・自己紹介・性別）だけ
-- ---------------------------------------------------------------------
create function private.save_profile(
  p_nickname text,
  p_experience_level text,
  p_bio text,
  p_gender text
)
  returns void
  language plpgsql
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.save_profile(text, text, text, text) from public, anon, authenticated, service_role;
grant execute on function private.save_profile(text, text, text, text) to authenticated;

create function public.save_profile(
  p_nickname text,
  p_experience_level text,
  p_bio text default null,
  p_gender text default null
)
  returns void
  language sql
  security invoker
  set search_path = ''
as $$
  select private.save_profile(p_nickname, p_experience_level, p_bio, p_gender);
$$;

revoke all on function public.save_profile(text, text, text, text) from public, anon, authenticated, service_role;
grant execute on function public.save_profile(text, text, text, text) to authenticated;
