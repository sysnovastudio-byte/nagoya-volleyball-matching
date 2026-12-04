-- =====================================================================
-- 03_common.sql：共通の関数（docs/06 の4章の冒頭・6-2・6-3、docs/13 の2-3）
--
-- - 2つ以上の区分で使う関数とトリガー関数を置く
-- - search_path を空に固定し、参照するものにはスキーマ名を付ける（06の6-2）
-- - 関数は作るたびに PUBLIC から実行権限を取り消し、必要なロールだけに与える（06の6-1）
-- - 例外の文言は、決めたコードだけにする（個人情報や判定の中身を書かない。06の12-1 の #2）
--
-- PR 2 では、users・profiles・user_agreements・user_birthdates に使うものと、空白のみの判定を作る。
-- =====================================================================


-- ---------------------------------------------------------------------
-- 今の時刻（docs/13 の3-4、PR 10）【2026-12-02 ユーザーの決定：試験の中で今の時刻を固定できる形にする】
-- 処理本体は clock_timestamp() の代わりにこれを使う（ロックの後の時刻で比べる。06の5-0）。
-- 試験（pgTAP）は `select set_config('test.now', now()::text, true)` で、トランザクションの間だけ時刻を固定する。
-- 固定は postgres で接続したときだけ効く（Data API・Edge Function は authenticator で接続するため、
-- 利用者が値を入れても効かない）。外から実行させない
-- ---------------------------------------------------------------------
create function private.clock_now()
  returns timestamptz
  language sql
  volatile
  set search_path = ''
as $$
  select case
    when session_user = 'postgres' and current_setting('test.now', true) <> ''
      then current_setting('test.now', true)::timestamptz
    else clock_timestamp()
  end;
$$;

revoke all on function private.clock_now() from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 空白のみの判定（06の4章の冒頭）【2026-11-30 ユーザーの決定】
-- 見えない文字の一覧は、画面（frontend/src/lib/text.ts の INVISIBLE_CHARS）と同じにする。
-- 変えるときは両方を直す。U+0000 は text に入らないため U+0001 から。
--   U+0001〜U+0020（制御文字・半角空白）、U+007F〜U+00A0（制御文字・改行しない空白）、
--   U+1680、U+180E、U+2000〜U+200F（空白・ゼロ幅・LRM・RLM）、
--   U+2028〜U+202F（区切り・表示方向の埋め込み・狭い空白）、
--   U+205F〜U+206F（空白・単語結合子・表示方向の分離）、U+3000（全角空白）、U+FEFF
-- ---------------------------------------------------------------------

-- 見えない文字をすべて除く
create function private.remove_invisible_chars(p_value text)
  returns text
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select regexp_replace(
    p_value,
    '[\U00000001-\U00000020\U0000007F-\U000000A0\U00001680\U0000180E\U00002000-\U0000200F\U00002028-\U0000202F\U0000205F-\U0000206F\U00003000\U0000FEFF]',
    '',
    'g'
  );
$$;

revoke all on function private.remove_invisible_chars(text) from public, anon, authenticated, service_role;

-- 見えない文字のほかに1文字以上あるか。null は null（CHECK では通る。必須は NOT NULL で守る）
create function private.has_visible_text(p_value text)
  returns boolean
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select private.remove_invisible_chars(p_value) <> '';
$$;

revoke all on function private.has_visible_text(text) from public, anon, authenticated, service_role;

-- 「空白のみ不可」の列（01_tables.sql）。関数が 01 より後に読まれるため、ここで加える
alter table public.profiles
  add constraint profiles_nickname_visible_check check (private.has_visible_text(nickname));

alter table public.events
  add constraint events_title_visible_check check (private.has_visible_text(title));

alter table public.event_locations
  add constraint event_locations_address_visible_check check (private.has_visible_text(address));

alter table public.messages
  add constraint messages_body_visible_check check (private.has_visible_text(body));


-- ---------------------------------------------------------------------
-- トリガー関数
-- ---------------------------------------------------------------------

-- updated_at を DB 側で設定する（06の4章の冒頭）
create function private.set_updated_at()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

revoke all on function private.set_updated_at() from public, anon, authenticated, service_role;

-- 変更しない列の変更を拒否する（06の4章の冒頭）。引数に列の名前を並べる。
-- 動的な SQL を使わず、行を jsonb にして比べる（06の6-2）
create function private.forbid_immutable_columns()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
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
$$;

revoke all on function private.forbid_immutable_columns() from public, anon, authenticated, service_role;

-- 更新そのものを拒否する（追加だけを許す表。06の4-17）
create function private.forbid_update()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  raise exception using errcode = 'P0001', message = 'update_not_allowed';
end;
$$;

revoke all on function private.forbid_update() from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 日付
-- ---------------------------------------------------------------------

-- 日時を日本時間の日付にする。接続の時間帯の設定によらない（06の4-21）
create function private.jst_date(p_at timestamptz)
  returns date
  language sql
  stable
  set search_path = ''
as $$
  select (p_at at time zone 'Asia/Tokyo')::date;
$$;

revoke all on function private.jst_date(timestamptz) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 規約等の版（06の4-17）
-- ---------------------------------------------------------------------

-- 現在の版。施行日を迎えた最新の版。版は施行日の YYYY-MM-DD。
-- 仮の文章の間は開発用の日付を使い、本番の前に正式な施行日にする【2026-11-30 ユーザーの決定】。
-- 書き込みに必要な最低の版も、MVP では現在の版と同じにする
create function private.current_document_versions()
  returns table (document text, version text)
  language sql
  stable
  set search_path = ''
as $$
  select d.document, max(d.version)
  from (
    values
      ('terms', '2026-12-01'),
      ('privacy', '2026-12-01'),
      ('message_review', '2026-12-01')
  ) as d (document, version)
  where d.version::date <= private.jst_date(now())
  group by d.document;
$$;

revoke all on function private.current_document_versions() from public, anon, authenticated, service_role;

-- 現在の版のすべてに同意しているか
create function private.has_current_agreements(p_user_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.has_current_agreements(uuid) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 共通の検証（06の6-3）
-- role・status は JWT に入れず、毎回 DB で確かめる
-- ---------------------------------------------------------------------

-- RLS 用。ログイン済みで status が active（06の6-3）。
-- RLS は呼び出した人の権限で判定を呼ぶため、authenticated に EXECUTE を与える（06の6-1）
create function private.is_active_user()
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select exists (
    select 1
    from public.users as u
    where u.id = (select auth.uid())
      and u.status = 'active'
  );
$$;

revoke all on function private.is_active_user() from public, anon, authenticated, service_role;
grant execute on function private.is_active_user() to authenticated;

-- 一般ユーザーの閲覧用の本体。ログイン済み、active、role が user（06の6-3）。ID を返す。
-- p_uid は auth.uid()、またはサーバー専用の関数では Edge Function が検証済みの JWT から求めた ID（06の6-2）。
-- 利用者から呼べる関数では、引数の ID を渡さない
create function private.require_user_read_of(p_uid uuid)
  returns uuid
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.require_user_read_of(uuid) from public, anon, authenticated, service_role;

-- 一般ユーザーの閲覧用。操作者は auth.uid()
create function private.require_user_read()
  returns uuid
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select private.require_user_read_of(auth.uid());
$$;

revoke all on function private.require_user_read() from public, anon, authenticated, service_role;

-- 書き込み用の本体。require_user_read_of に加え、必要な版の規約等に同意している、profiles の行がある
-- （p_require_profile が false のときは profiles を求めない。save_profile 用）（06の6-3）。
-- users の行ロックは、呼び出し元が5-0の順序で先に取る
create function private.require_member_of(p_uid uuid, p_require_profile boolean)
  returns uuid
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.require_member_of(uuid, boolean) from public, anon, authenticated, service_role;

-- 書き込み用。操作者は auth.uid()
create function private.require_member(p_require_profile boolean default true)
  returns uuid
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select private.require_member_of(auth.uid(), p_require_profile);
$$;

revoke all on function private.require_member(boolean) from public, anon, authenticated, service_role;


-- 管理者用（06の6-3、PR 8）。ログイン済み、active、role が admin、多要素認証済みのセッション（JWT の aal が aal2）。
-- aal は Supabase Auth が署名した JWT の値（利用者は変えられない）。role・status は JWT に頼らず毎回 DB で確かめる
create function private.require_admin()
  returns uuid
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.require_admin() from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 操作回数（06の5-10・14-2、PR 3）
-- 上限の数値はここだけで管理する。行は消えない表を数える（14-2）。
-- 「1日」は直近24時間（DB-05）。ロックを待った分ずれないよう clock_timestamp() で比べる
-- ---------------------------------------------------------------------

-- 操作ごとの上限（1日あたり。send_message_* は名前の期間あたり）
create function private.rate_limit_of(p_action text)
  returns integer
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select case p_action
    when 'create_event' then 5
    when 'apply_to_event' then 20
    when 'start_conversation' then 10
    when 'send_message_minute' then 10
    when 'send_message_hour' then 60
    when 'submit_report' then 10
  end;
$$;

revoke all on function private.rate_limit_of(text) from public, anon, authenticated, service_role;

-- 利用者と操作の種類ごとの勧告的ロック（5-0 のロックの順序の1番目）。トランザクションの終わりで外れる
create function private.lock_rate_limit(p_action text, p_user_id uuid)
  returns void
  language sql
  volatile
  set search_path = ''
as $$
  select pg_advisory_xact_lock(hashtextextended(p_action || ':' || p_user_id::text, 0));
$$;

revoke all on function private.lock_rate_limit(text, uuid) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 相手の事情（06の5-0・5-3、PR 5）。申請（30）と会話（40）で使う。
-- 相手が利用中の一般ユーザーで、どちらもブロックしていなければ true（PR 6）。
-- blocks は本人しか読めないため、ここ（SECURITY DEFINER）で判定する。呼び出し元は users を先にロックする
-- ---------------------------------------------------------------------
create function private.is_counterpart_available(p_self uuid, p_other uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select exists (
    select 1 from public.users as u
    where u.id = p_other and u.status = 'active' and u.role = 'user'
  )
  and not exists (
    select 1 from public.blocks as b
    where (b.blocker_id = p_self and b.blocked_id = p_other)
       or (b.blocker_id = p_other and b.blocked_id = p_self)
  );
$$;

revoke all on function private.is_counterpart_available(uuid, uuid) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 通知を作る（06の4-11・5-13、PR 7）。申請（30）と募集（20）の通知で使う。
-- 業務処理と同じトランザクションで呼ぶ（処理が失敗すれば通知も残らない）。
-- 同じ受け取る人・同じ鍵（dedupe_key）がすでにあれば何もしない（本人が削除した行も残るため、作り直さない）。
-- 退会の手続き中・退会した人には作らない
-- ---------------------------------------------------------------------
create function private.create_notification(
  p_user_id uuid,
  p_type text,
  p_event_id uuid,
  p_participant_id uuid,
  p_dedupe_key text
)
  returns void
  language sql
  volatile
  security definer
  set search_path = ''
as $$
  insert into public.notifications (user_id, type, event_id, participant_id, dedupe_key)
  select p_user_id, p_type, p_event_id, p_participant_id, p_dedupe_key
  from public.users as u
  where u.id = p_user_id and u.status not in ('withdrawing', 'withdrawn')
  on conflict on constraint notifications_dedupe_unique do nothing;
$$;

revoke all on function private.create_notification(uuid, text, uuid, uuid, text) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 利用停止（70）・退会（80）で、開催開始前で中止・非表示でない募集への参加を取り消す（5-8 の段階1の3、5-9 の3）。
-- 承認済みはキャンセル（主催者へ参加のキャンセルを通知。理由は示さない）、承認待ちは取り下げ（通知しない。Q-15）。
-- 呼び出し元が users（対象）と、影響のある募集（ID 順）を先にロックする（5-0）
-- ---------------------------------------------------------------------
create function private.cancel_upcoming_participations(p_user_id uuid, p_now timestamptz)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.cancel_upcoming_participations(uuid, timestamptz) from public, anon, authenticated, service_role;
