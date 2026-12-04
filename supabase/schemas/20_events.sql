-- =====================================================================
-- 20_events.sql：募集（events・event_locations・event_photos）の関数・ポリシー・トリガーと、
-- 募集の写真の Storage のポリシー（docs/13 の PR 3、docs/06 の4-3・4-4・4-20・5-4・5-12・6-5・7-1・14-3）
--
-- - 入口は public（SECURITY INVOKER）、処理本体と判定は private（SECURITY DEFINER）。docs/13 の2-4 の B
-- - 未ログイン（anon）が使えるのは list_events・get_event と、写真の期限付きURLを作るときの
--   Storage のポリシーの判定（can_view_event_photo）だけ【2026-12-02 ユーザーの決定：期限付きURLは Storage のポリシーで作る】
-- - 写真のファイルは Edge Function（別のPR）が service_role で置く。利用者には Storage の
--   追加・上書き・削除のポリシーを作らない（06の7-1）
-- - 中止・非表示の通知は private.notify_event（PR 7）。業務処理と同じトランザクションで作る
-- =====================================================================


-- ---------------------------------------------------------------------
-- 募集の状態（06の5-12・14-3）。上から順に、最初に当てはまるものを今の状態とする。
-- MVP には締切（closed）がない（M-03）。画面と各関数で同じ判定を使う
-- ---------------------------------------------------------------------
create function private.event_state(
  p_status text,
  p_hidden_at timestamptz,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_capacity integer,
  p_approved_count bigint,
  p_now timestamptz
)
  returns text
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select case
    when p_hidden_at is not null then 'hidden'
    when p_status = 'cancelled' then 'cancelled'
    when p_now > p_ends_at then 'ended'
    when p_now >= p_starts_at then 'ongoing'
    when p_approved_count >= p_capacity then 'full'
    else 'open'
  end;
$$;

revoke all on function private.event_state(text, timestamptz, timestamptz, timestamptz, integer, bigint, timestamptz)
  from public, anon, authenticated, service_role;

-- 承認済みの人数（5-1）
create function private.approved_count(p_event_id uuid)
  returns bigint
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select count(*)
  from public.event_participants as ep
  where ep.event_id = p_event_id and ep.status = 'approved';
$$;

revoke all on function private.approved_count(uuid) from public, anon, authenticated, service_role;

-- 見ている人。利用中（active）の一般ユーザーのときだけID、ほかは null。
-- 停止中・退会中・管理者・未ログインは、未ログインと同じ範囲を見る（06の6-4）
create function private.current_member()
  returns uuid
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select u.id
  from public.users as u
  where u.id = (select auth.uid())
    and u.status = 'active'
    and u.role = 'user';
$$;

revoke all on function private.current_member() from public, anon, authenticated, service_role;

-- その人が、その募集に申請したことがあるか（状態を問わない。06の5-12 の DB-08）
create function private.has_applied(p_event_id uuid, p_user_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select p_user_id is not null and exists (
    select 1
    from public.event_participants as ep
    where ep.event_id = p_event_id and ep.user_id = p_user_id
  );
$$;

revoke all on function private.has_applied(uuid, uuid) from public, anon, authenticated, service_role;

-- 募集の詳細（公開の項目）を見られるか（06の5-12・6-4）。
-- 非表示：だれも見られない（主催者・申請したことがある人には、関数が開催日時だけを返す）
-- 中止・終了：主催者と申請したことがある人だけ（DB-08）。開催前・開催中：全員（未ログインを含む）
create function private.can_view_event(
  p_event_id uuid,
  p_host_id uuid,
  p_status text,
  p_hidden_at timestamptz,
  p_ends_at timestamptz,
  p_viewer uuid
)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select p_hidden_at is null
    and (
      (p_status <> 'cancelled' and now() <= p_ends_at)
      or (p_viewer is not null and (p_viewer = p_host_id or private.has_applied(p_event_id, p_viewer)))
    );
$$;

revoke all on function private.can_view_event(uuid, uuid, text, timestamptz, timestamptz, uuid)
  from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- RLS で使う判定（authenticated が実行できる。06の6-1）
-- ---------------------------------------------------------------------

-- 自分が申請したことがある募集か（events の RLS）
create function private.has_applied_event(p_event_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select private.has_applied(p_event_id, (select auth.uid()));
$$;

revoke all on function private.has_applied_event(uuid) from public, anon, authenticated, service_role;
grant execute on function private.has_applied_event(uuid) to authenticated;

-- 住所を読めるか（06の5-4）。
-- 主催者：利用中で、募集が非表示でない（終了・中止の後も読める）。
-- 参加者（PR 4）：利用中、**今** approved、募集が中止・非表示でない、今が ends_at 以前。
-- 取り消し・キャンセルの後は読めない。管理者を含むほかの人は読めない
create function private.can_read_event_location(p_event_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select exists (
    select 1
    from public.events as e
    join public.users as u on u.id = e.host_id
    where e.id = p_event_id
      and e.host_id = (select auth.uid())
      and e.hidden_at is null
      and u.status = 'active'
      and u.role = 'user'
  )
  or exists (
    select 1
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    join public.users as u on u.id = ep.user_id
    where ep.event_id = p_event_id
      and ep.user_id = (select auth.uid())
      and ep.status = 'approved'
      and e.hidden_at is null
      and e.status <> 'cancelled'
      and now() <= e.ends_at
      and u.status = 'active'
      and u.role = 'user'
  );
$$;

revoke all on function private.can_read_event_location(uuid) from public, anon, authenticated, service_role;
grant execute on function private.can_read_event_location(uuid) to authenticated;

-- 写真のファイル（本体・小さい版）を見られるか（06の7-1。Storage の SELECT のポリシー）。
-- 置き場所が event_photos の行と一致し、その募集の詳細を見られる人（5-12）だけ。
-- 期限付きURLの作成・ファイルの一覧はどちらもこの判定を通るため、一覧で見えるのは、
-- get_event で返している写真の置き場所だけ【2026-12-02 ユーザーの決定：A】
create function private.can_view_event_photo(p_object_name text)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select exists (
    select 1
    from public.event_photos as p
    join public.events as e on e.id = p.event_id
    where split_part(p_object_name, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      and p.event_id = split_part(p_object_name, '/', 1)::uuid
      and p_object_name in (p.storage_path, p.thumbnail_path)
      and private.can_view_event(e.id, e.host_id, e.status, e.hidden_at, e.ends_at, private.current_member())
  );
$$;

revoke all on function private.can_view_event_photo(text) from public, anon, authenticated, service_role;
grant execute on function private.can_view_event_photo(text) to anon, authenticated;


-- ---------------------------------------------------------------------
-- トリガー（4-3・4-4・4-20）
-- ---------------------------------------------------------------------

-- 状態の変化：MVP は open → cancelled だけ（中止は戻せない。Q-16、14-3）。
-- 非表示（hidden_at）・主催者の一覧からの削除（hidden_by_host_at）・中止の日時は、一度設定したら変えない
create function private.check_event_change()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  if (old.status = 'cancelled' and new.status <> 'cancelled')
    or (old.cancelled_at is not null and new.cancelled_at is distinct from old.cancelled_at)
    or (old.hidden_at is not null and new.hidden_at is distinct from old.hidden_at)
    or (old.hidden_by_host_at is not null and new.hidden_by_host_at is distinct from old.hidden_by_host_at)
  then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$$;

revoke all on function private.check_event_change() from public, anon, authenticated, service_role;

create trigger events_status_change
  before update on public.events
  for each row execute function private.check_event_change();

create trigger events_immutable
  before update on public.events
  for each row execute function private.forbid_immutable_columns('id', 'host_id', 'sport', 'client_request_id', 'created_at');

create trigger events_updated_at
  before update on public.events
  for each row execute function private.set_updated_at();

create trigger event_locations_immutable
  before update on public.event_locations
  for each row execute function private.forbid_immutable_columns('event_id');

create trigger event_locations_updated_at
  before update on public.event_locations
  for each row execute function private.set_updated_at();

-- 写真は作成後に変えない（M-02）
create trigger event_photos_no_update
  before update on public.event_photos
  for each row execute function private.forbid_update();


-- ---------------------------------------------------------------------
-- RLS（06の6-4）
-- events：非表示でなく、終了・中止していないもの。終了・中止したもの（非表示を除く）は、
-- 主催者と申請したことがある人。どちらも利用中（active）だけ。
-- 未ログイン・停止中の人は表を読めず、list_events・get_event を使う
-- event_locations：5-4 の条件（判定関数）
-- event_photos：表の権限を与えない。get_event・list_events が置き場所を返す
-- ---------------------------------------------------------------------
create policy events_select_visible
  on public.events
  for select
  to authenticated
  using (
    hidden_at is null
    and (select private.is_active_user())
    and (
      (status <> 'cancelled' and ends_at >= now())
      or host_id = (select auth.uid())
      or private.has_applied_event(id)
    )
  );

create policy event_locations_select_allowed
  on public.event_locations
  for select
  to authenticated
  using (private.can_read_event_location(event_id));


-- ---------------------------------------------------------------------
-- list_events（06の6-5、14-3）：全員（未ログインを含む）
-- 開催前で、非表示・中止でない募集を、開催日時・ID の順に返す。住所・主催者のIDは返さない。
-- 絞り込み：日付の範囲（日本時間の開催日。両端を含む）・市町村・区（名古屋市のときだけ）・
-- 受付の状態（open／full）。件数（p_limit：1〜50）と位置（p_offset）。総数は total_count。
-- 位置が総数を超えると行を返さない（総数も返らない）
-- 写真は1枚目の小さい版の置き場所だけを返す。画面が期限付きURLを作る
-- ---------------------------------------------------------------------
create function private.list_events(
  p_date_from date,
  p_date_to date,
  p_municipality text,
  p_ward text,
  p_availability text,
  p_limit integer,
  p_offset integer
)
  returns table (
    id uuid,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    municipality text,
    ward text,
    target_levels text[],
    kind text,
    description text,
    belongings text,
    capacity integer,
    remaining integer,
    fee integer,
    host_nickname text,
    state text,
    thumbnail_path text,
    total_count bigint
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_now timestamptz := now();
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;
  if (p_ward is not null and p_municipality is distinct from 'nagoya')
    or (p_availability is not null and p_availability not in ('open', 'full'))
    or (p_date_from is not null and p_date_to is not null and p_date_from > p_date_to)
  then
    raise exception using errcode = 'P0001', message = 'invalid_filter';
  end if;

  return query
    with candidates as (
      select
        e.*,
        private.event_state(
          e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity,
          private.approved_count(e.id), v_now
        ) as current_state,
        private.approved_count(e.id) as approved
      from public.events as e
      where e.hidden_at is null
        and e.status <> 'cancelled'
        and e.starts_at > v_now
        and (p_date_from is null or e.starts_at >= (p_date_from::timestamp at time zone 'Asia/Tokyo'))
        and (p_date_to is null or e.starts_at < ((p_date_to + 1)::timestamp at time zone 'Asia/Tokyo'))
        and (p_municipality is null or e.municipality = p_municipality)
        and (p_ward is null or e.ward = p_ward)
    )
    select
      c.id,
      c.title,
      c.starts_at,
      c.ends_at,
      c.municipality,
      c.ward,
      c.target_levels,
      c.kind,
      c.description,
      c.belongings,
      c.capacity,
      greatest(c.capacity - c.approved, 0)::integer,
      c.fee,
      p.nickname,
      c.current_state,
      ph.thumbnail_path,
      count(*) over ()
    from candidates as c
    left join public.profiles as p on p.user_id = c.host_id
    left join public.event_photos as ph on ph.event_id = c.id and ph.sort_order = 1
    where p_availability is null or c.current_state = p_availability
    order by c.starts_at, c.id
    limit p_limit
    offset p_offset;
end;
$$;

revoke all on function private.list_events(date, date, text, text, text, integer, integer)
  from public, anon, authenticated, service_role;
grant execute on function private.list_events(date, date, text, text, text, integer, integer)
  to anon, authenticated;

create function public.list_events(
  p_date_from date default null,
  p_date_to date default null,
  p_municipality text default null,
  p_ward text default null,
  p_availability text default null,
  p_limit integer default 10,
  p_offset integer default 0
)
  returns table (
    id uuid,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    municipality text,
    ward text,
    target_levels text[],
    kind text,
    description text,
    belongings text,
    capacity integer,
    remaining integer,
    fee integer,
    host_nickname text,
    state text,
    thumbnail_path text,
    total_count bigint
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.list_events(
    p_date_from, p_date_to, p_municipality, p_ward, p_availability, p_limit, p_offset
  );
$$;

revoke all on function public.list_events(date, date, text, text, text, integer, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.list_events(date, date, text, text, text, integer, integer)
  to anon, authenticated;


-- ---------------------------------------------------------------------
-- get_event（06の6-5、5-12）：全員（未ログインを含む）
-- 見られない募集・ない募集は、どちらも行を返さない（DB-08）。
-- 非表示の募集は、主催者と申請したことがある人にだけ、非表示であることと開催日時を返す（DB-07）。
-- 住所は返さない（event_locations の RLS で、見てよい人だけが読む。5-4）。
-- ログイン済みの一般ユーザーには、主催者か・自分の最新の申請を返し、主催者にだけ人数を返す（SD-01）
-- 写真は置き場所を返し、画面が期限付きURLを作る
-- ---------------------------------------------------------------------
create function private.get_event(p_event_id uuid)
  returns table (
    id uuid,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    municipality text,
    ward text,
    target_levels text[],
    kind text,
    description text,
    belongings text,
    capacity integer,
    remaining integer,
    fee integer,
    website_url text,
    host_nickname text,
    state text,
    is_hidden boolean,
    is_host boolean,
    my_application_id uuid,
    my_application_status text,
    my_can_reapply boolean,
    approved_count bigint,
    pending_count bigint,
    photos jsonb
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_viewer uuid := private.current_member();
  v_event public.events;
  v_is_host boolean;
  v_applied boolean;
  v_approved bigint;
  v_app public.event_participants;
begin
  select * into v_event from public.events as e where e.id = p_event_id;
  if not found then
    return;
  end if;

  v_is_host := v_viewer is not null and v_viewer = v_event.host_id;
  v_applied := private.has_applied(v_event.id, v_viewer);

  if v_event.hidden_at is not null then
    if not (v_is_host or v_applied) then
      return;
    end if;
  elsif not private.can_view_event(
    v_event.id, v_event.host_id, v_event.status, v_event.hidden_at, v_event.ends_at, v_viewer
  ) then
    return;
  end if;

  if v_applied then
    select * into v_app
    from public.event_participants as ep
    where ep.event_id = v_event.id and ep.user_id = v_viewer
    order by ep.attempt_no desc
    limit 1;
  end if;

  -- 非表示：開催日時と、見ている人との関係だけ（人数・写真・公開の項目は返さない）
  if v_event.hidden_at is not null then
    return query select
      v_event.id, null::text, v_event.starts_at, v_event.ends_at, null::text, null::text, null::text[],
      null::text, null::text, null::text, null::integer, null::integer, null::integer, null::text,
      null::text, 'hidden'::text, true, v_is_host, v_app.id, v_app.status,
      false, null::bigint, null::bigint, '[]'::jsonb;
    return;
  end if;

  v_approved := private.approved_count(v_event.id);

  return query select
    v_event.id,
    v_event.title,
    v_event.starts_at,
    v_event.ends_at,
    v_event.municipality,
    v_event.ward,
    v_event.target_levels,
    v_event.kind,
    v_event.description,
    v_event.belongings,
    v_event.capacity,
    greatest(v_event.capacity - v_approved, 0)::integer,
    v_event.fee,
    v_event.website_url,
    (select p.nickname from public.profiles as p where p.user_id = v_event.host_id),
    private.event_state(
      v_event.status, v_event.hidden_at, v_event.starts_at, v_event.ends_at, v_event.capacity,
      v_approved, now()
    ),
    false,
    v_is_host,
    v_app.id,
    v_app.status,
    coalesce(v_app.status in ('cancelled', 'retracted') and v_app.attempt_no < 3, false),
    case when v_is_host then v_approved end,
    case when v_is_host then (
      select count(*) from public.event_participants as ep
      where ep.event_id = v_event.id and ep.status = 'pending'
    ) end,
    coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', ph.id,
          'storage_path', ph.storage_path,
          'width', ph.width,
          'height', ph.height,
          'thumbnail_path', ph.thumbnail_path,
          'thumbnail_width', ph.thumbnail_width,
          'thumbnail_height', ph.thumbnail_height
        )
        order by ph.sort_order
      )
      from public.event_photos as ph
      where ph.event_id = v_event.id
    ), '[]'::jsonb);
end;
$$;

revoke all on function private.get_event(uuid) from public, anon, authenticated, service_role;
grant execute on function private.get_event(uuid) to anon, authenticated;

create function public.get_event(p_event_id uuid)
  returns table (
    id uuid,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    municipality text,
    ward text,
    target_levels text[],
    kind text,
    description text,
    belongings text,
    capacity integer,
    remaining integer,
    fee integer,
    website_url text,
    host_nickname text,
    state text,
    is_hidden boolean,
    is_host boolean,
    my_application_id uuid,
    my_application_status text,
    my_can_reapply boolean,
    approved_count bigint,
    pending_count bigint,
    photos jsonb
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.get_event(p_event_id);
$$;

revoke all on function public.get_event(uuid) from public, anon, authenticated, service_role;
grant execute on function public.get_event(uuid) to anon, authenticated;


-- ---------------------------------------------------------------------
-- get_my_events（06の6-5、EVT-06）：主催者。1回50件まで
-- 自分の募集を開催日時の順に返す。非表示の募集は、IDと開催日時だけ（5-12）。
-- 主催者が一覧から削除した募集（hidden_by_host_at）は返さない【2026-11-30 ユーザーの決定】
-- ---------------------------------------------------------------------
create function private.get_my_events(p_limit integer, p_offset integer)
  returns table (
    id uuid,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    state text,
    capacity integer,
    approved_count bigint,
    pending_count bigint
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_uid uuid := private.require_user_read();
  v_now timestamptz := now();
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;

  return query
    select
      e.id,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      case when e.hidden_at is null then private.event_state(
        e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), v_now
      ) end,
      case when e.hidden_at is null then e.capacity end,
      case when e.hidden_at is null then private.approved_count(e.id) end,
      case when e.hidden_at is null then (
        select count(*) from public.event_participants as ep
        where ep.event_id = e.id and ep.status = 'pending'
      ) end
    from public.events as e
    where e.host_id = v_uid
      and e.hidden_by_host_at is null
    order by e.starts_at, e.id
    limit p_limit
    offset p_offset;
end;
$$;

revoke all on function private.get_my_events(integer, integer) from public, anon, authenticated, service_role;
grant execute on function private.get_my_events(integer, integer) to authenticated;

create function public.get_my_events(p_limit integer default 50, p_offset integer default 0)
  returns table (
    id uuid,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    state text,
    capacity integer,
    approved_count bigint,
    pending_count bigint
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.get_my_events(p_limit, p_offset);
$$;

revoke all on function public.get_my_events(integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.get_my_events(integer, integer) to authenticated;


-- ---------------------------------------------------------------------
-- has_hosted_events（06の6-5）：本人。募集したことがあるか（真偽だけ）。
-- 一覧から削除した募集・非表示の募集も数える【2026-11-30 ユーザーの決定】
-- ---------------------------------------------------------------------
create function private.has_hosted_events()
  returns boolean
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := private.require_user_read();
begin
  return exists (select 1 from public.events as e where e.host_id = v_uid);
end;
$$;

revoke all on function private.has_hosted_events() from public, anon, authenticated, service_role;
grant execute on function private.has_hosted_events() to authenticated;

create function public.has_hosted_events()
  returns boolean
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.has_hosted_events();
$$;

revoke all on function public.has_hosted_events() from public, anon, authenticated, service_role;
grant execute on function public.has_hosted_events() to authenticated;


-- ---------------------------------------------------------------------
-- create_event（06の6-5、4-3・5-0・5-10・14-2）：ログイン済みの一般ユーザー（プロフィールあり）
-- 1. 回数の勧告的ロック → 2. users（自分、FOR SHARE）→ 共通の検証
-- 3. 同じ client_request_id の募集があれば、回数に数えずにそのIDを返す（二重送信）
-- 4. 直近24時間の作成が上限（5件）なら断る（中止しても減らない）
-- 5. 開始が未来で1年以内（ロックの後の private.clock_now() で比べる）。24時間以内は CHECK
-- 6. 募集と住所を同じトランザクションで作る。sport は volleyball に固定する【2026-11-30 ユーザーの決定】
-- ---------------------------------------------------------------------
create function private.create_event(
  p_client_request_id uuid,
  p_title text,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_municipality text,
  p_ward text,
  p_target_levels text[],
  p_kind text,
  p_description text,
  p_belongings text,
  p_capacity integer,
  p_fee integer,
  p_website_url text,
  p_venue_name text,
  p_address text,
  p_note text
)
  returns uuid
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.create_event(
  uuid, text, timestamptz, timestamptz, text, text, text[], text, text, text, integer, integer, text, text, text, text
) from public, anon, authenticated, service_role;
grant execute on function private.create_event(
  uuid, text, timestamptz, timestamptz, text, text, text[], text, text, text, integer, integer, text, text, text, text
) to authenticated;

create function public.create_event(
  p_client_request_id uuid,
  p_title text,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_municipality text,
  p_ward text,
  p_target_levels text[],
  p_kind text,
  p_description text,
  p_belongings text,
  p_capacity integer,
  p_fee integer,
  p_website_url text,
  p_venue_name text,
  p_address text,
  p_note text
)
  returns uuid
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.create_event(
    p_client_request_id, p_title, p_starts_at, p_ends_at, p_municipality, p_ward, p_target_levels, p_kind,
    p_description, p_belongings, p_capacity, p_fee, p_website_url, p_venue_name, p_address, p_note
  );
$$;

revoke all on function public.create_event(
  uuid, text, timestamptz, timestamptz, text, text, text[], text, text, text, integer, integer, text, text, text, text
) from public, anon, authenticated, service_role;
grant execute on function public.create_event(
  uuid, text, timestamptz, timestamptz, text, text, text[], text, text, text, integer, integer, text, text, text, text
) to authenticated;


-- ---------------------------------------------------------------------
-- 募集の通知（5-13、PR 7）。業務処理と同じトランザクションで、募集の行をロックした後に呼ぶ
-- cancelled：承認待ち・承認済みの人へ event_cancelled（dedupe_key は event:<ID>:cancelled）。
--   利用停止にともなう中止（PR 8）も同じ種類・同じ鍵
-- hidden：承認待ち・承認済みの人と主催者へ event_hidden（event:<ID>:hidden:<措置の ID>）。
--   終了・中止していた募集は主催者だけ（DB-24。開催中は終了に含めない）。中止を重ねて通知しない（14-3）。
--   管理者の非表示（PR 8。措置の ID は moderation_actions.id）が、募集を更新する前に呼ぶ（更新の前の状態で受け取る人を決めるため）
-- ---------------------------------------------------------------------
create function private.notify_event(p_event_id uuid, p_kind text, p_action_id bigint)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.notify_event(uuid, text, bigint) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- cancel_event（06の6-5、14-3）：主催者。開催開始前だけ。戻せない（Q-16）
-- ロック：users（自分、FOR SHARE）→ events（FOR NO KEY UPDATE）（5-0）。
-- ない・主催者でない・非表示は、どれも event_not_found（他人の募集があるかを知らせない）
-- 申請の状態は変えない（5-12）。承認待ち・承認済みの人に中止を通知する（5-13）
-- ---------------------------------------------------------------------
create function private.cancel_event(p_event_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.cancel_event(uuid) from public, anon, authenticated, service_role;
grant execute on function private.cancel_event(uuid) to authenticated;

create function public.cancel_event(p_event_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.cancel_event(p_event_id);
$$;

revoke all on function public.cancel_event(uuid) from public, anon, authenticated, service_role;
grant execute on function public.cancel_event(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- hide_my_event（06の6-5、4-3）：主催者。「募集一覧」から削除する【2026-11-30 ユーザーの決定】
-- 終了・中止した募集と、管理者が非表示にした募集だけ。開催前・開催中で非表示でない募集は not_hideable。
-- ない・主催者でない・削除済みは event_not_found。行は消さず、hidden_by_host_at を設定する（戻さない）
-- ---------------------------------------------------------------------
create function private.hide_my_event(p_event_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.hide_my_event(uuid) from public, anon, authenticated, service_role;
grant execute on function private.hide_my_event(uuid) to authenticated;

create function public.hide_my_event(p_event_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.hide_my_event(p_event_id);
$$;

revoke all on function public.hide_my_event(uuid) from public, anon, authenticated, service_role;
grant execute on function public.hide_my_event(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- add_event_photo（06の4-20・7-1、docs/13 の PR 3・写真の Edge Function の PR）：**サーバー専用**。
-- 写真を置く Edge Function（supabase/functions/upload-event-photo）だけが service_role で呼ぶ
-- 【2026-12-02 ユーザーの決定：authenticated から呼べないようにする】。
-- Edge Function が、メタデータを切り取ったファイルを先に置き、この関数で記録する。
-- p_host_id は、Edge Function が検証済みの JWT から求めた操作者（06の6-2。利用者の入力を渡さない）。
-- p_photo_id は、Edge Function が決めてファイルの名前に使った ID。
-- 主催者。開催開始前で、中止・非表示でない募集。3枚まで。「写っている人の同意を得ています」が必須。
-- ロック：users（操作者、FOR SHARE）→ events（FOR NO KEY UPDATE。枚数を数える間、同じ募集への追加を待たせる）
-- ---------------------------------------------------------------------
create function private.add_event_photo(
  p_host_id uuid,
  p_event_id uuid,
  p_photo_id uuid,
  p_byte_size integer,
  p_width integer,
  p_height integer,
  p_thumbnail_byte_size integer,
  p_thumbnail_width integer,
  p_thumbnail_height integer,
  p_consent_confirmed boolean
)
  returns table (photo_id uuid, storage_path text, thumbnail_path text)
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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
$$;

revoke all on function private.add_event_photo(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean)
  from public, anon, authenticated, service_role;
grant execute on function private.add_event_photo(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean)
  to service_role;

create function public.add_event_photo(
  p_host_id uuid,
  p_event_id uuid,
  p_photo_id uuid,
  p_byte_size integer,
  p_width integer,
  p_height integer,
  p_thumbnail_byte_size integer,
  p_thumbnail_width integer,
  p_thumbnail_height integer,
  p_consent_confirmed boolean
)
  returns table (photo_id uuid, storage_path text, thumbnail_path text)
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select * from private.add_event_photo(
    p_host_id, p_event_id, p_photo_id, p_byte_size, p_width, p_height,
    p_thumbnail_byte_size, p_thumbnail_width, p_thumbnail_height, p_consent_confirmed
  );
$$;

revoke all on function public.add_event_photo(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean)
  from public, anon, authenticated, service_role;
grant execute on function public.add_event_photo(uuid, uuid, uuid, integer, integer, integer, integer, integer, integer, boolean)
  to service_role;


-- ---------------------------------------------------------------------
-- 募集の写真の Storage のポリシー（06の7-1、12-1 の#6）
-- バケット event-photos（非公開、JPEG だけ、2MBまで。supabase/config.jsonc）。
-- 閲覧（期限付きURLの作成）：その募集の詳細を見られる人（5-12）だけ。未ログインを含む。
-- 追加・上書き・削除：利用者には許可しない（ポリシーを作らない）。ファイルは Edge Function が
-- service_role で置く。画像を描き直さず、位置情報など（EXIF・XMP・IPTC などのメタデータ）の部分を切り取る
-- ---------------------------------------------------------------------
create policy event_photos_select_viewable
  on storage.objects
  for select
  to anon, authenticated
  using (bucket_id = 'event-photos' and private.can_view_event_photo(name));
