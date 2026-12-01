-- =====================================================================
-- 90_verify_12_1.sql：docs/06 の12-1 の #1・#2・#8 を確かめる、捨てる前提の表と関数（docs/13 の PR 1）
--
-- 名前はすべて zz_verify_ で始める。確かめた後、このファイルを消して、消す移行を作る。
-- 表は架空のデータだけを置く。開発用プロジェクト（volleiko-dev）でだけ使う。
-- =====================================================================


-- ---------------------------------------------------------------------
-- #1：public の入口（SECURITY INVOKER）から private の処理本体（SECURITY DEFINER）を、
--     anon・authenticated・service_role で呼べるか
--     private スキーマの USAGE は与えない（02_grants.sql）。関数の EXECUTE だけを与える
--     比べるため、入口が SECURITY DEFINER のもの（12-1 の「想定どおりでない場合」の案）も作る
-- ---------------------------------------------------------------------
create function private.zz_verify_body()
returns text
language sql
security definer
set search_path = ''
as $$
  select 'ok:' || current_user;
$$;

create function public.zz_verify_entry_invoker()
returns text
language sql
security invoker
set search_path = ''
as $$
  select private.zz_verify_body();
$$;

create function public.zz_verify_entry_definer()
returns text
language sql
security definer
set search_path = ''
as $$
  select private.zz_verify_body();
$$;

revoke all on function private.zz_verify_body() from public, anon, authenticated, service_role;
revoke all on function public.zz_verify_entry_invoker() from public, anon, authenticated, service_role;
revoke all on function public.zz_verify_entry_definer() from public, anon, authenticated, service_role;
grant execute on function private.zz_verify_body() to anon, authenticated, service_role;
grant execute on function public.zz_verify_entry_invoker() to anon, authenticated, service_role;
grant execute on function public.zz_verify_entry_definer() to anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- #2：登録時のトリガー（auth.users の追加の後）の拒否が、登録の失敗として画面に返るか
--     登録時の付加情報に zz_verify = 'reject' があるときだけ拒否する。ほかの登録には影響しない
-- ---------------------------------------------------------------------
create function private.zz_verify_reject_signup()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.raw_user_meta_data ->> 'zz_verify' = 'reject' then
    raise exception using
      errcode = 'P0001',
      message = 'zz_verify_rejected',
      detail = 'zz_verify：登録時のトリガーで拒否した';
  end if;
  return new;
end;
$$;

revoke all on function private.zz_verify_reject_signup() from public, anon, authenticated, service_role;

create trigger zz_verify_reject_signup
  after insert on auth.users
  for each row execute function private.zz_verify_reject_signup();


-- ---------------------------------------------------------------------
-- #8：5-0 のロックの順序で、同時に動かしてもデッドロックにならないか
--     表は users・events・event_participants・blocks を小さく真似たもの（private に置き、API に出さない）
--     関数は API から並べて呼ぶため anon に EXECUTE を与える（確かめる間だけ。架空のデータだけ）
--     ロックの順序：勧告的ロック → users（ID の小さい順）→ events → event_participants
--     zz_verify_bad_order は、わざと逆の順（events → users）に取る。試験がデッドロックを
--     見つけられることを確かめるための対照（docs/13 の3-2 の5）
-- ---------------------------------------------------------------------
create table private.zz_verify_users (
  id integer primary key,
  status text not null default 'active'
);

create table private.zz_verify_events (
  id integer primary key,
  host_id integer not null references private.zz_verify_users (id),
  capacity integer not null
);

create table private.zz_verify_participants (
  id bigint generated always as identity primary key,
  event_id integer not null references private.zz_verify_events (id),
  user_id integer not null references private.zz_verify_users (id),
  status text not null,
  constraint zz_verify_participants_unique unique (event_id, user_id)
);

create table private.zz_verify_blocks (
  blocker_id integer not null references private.zz_verify_users (id),
  blocked_id integer not null references private.zz_verify_users (id),
  constraint zz_verify_blocks_pkey primary key (blocker_id, blocked_id)
);

alter table private.zz_verify_users enable row level security;
alter table private.zz_verify_events enable row level security;
alter table private.zz_verify_participants enable row level security;
alter table private.zz_verify_blocks enable row level security;

revoke all on table
  private.zz_verify_users,
  private.zz_verify_events,
  private.zz_verify_participants,
  private.zz_verify_blocks
from public, anon, authenticated, service_role;
revoke all on sequence private.zz_verify_participants_id_seq
  from public, anon, authenticated, service_role;

-- 申請：操作者と主催者を FOR SHARE → 募集を FOR NO KEY UPDATE → 申請の行を加える
create function public.zz_verify_apply(p_user integer, p_event integer)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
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
$$;

-- 承認：主催者と申請者を FOR SHARE → 募集を FOR NO KEY UPDATE → 申請の行を FOR UPDATE → 数えて更新
create function public.zz_verify_approve(p_event integer, p_user integer)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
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
$$;

-- ブロック：両者を FOR NO KEY UPDATE（ID の小さい順）→ ブロックの行を加え、申請を取り消す
create function public.zz_verify_block(p_blocker integer, p_blocked integer)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  perform pg_advisory_xact_lock(hashtext('zz_block'), p_blocker);
  perform 1 from private.zz_verify_users
    where id in (p_blocker, p_blocked) order by id for no key update;
  perform pg_sleep(random() * 0.03);
  insert into private.zz_verify_blocks (blocker_id, blocked_id)
    values (p_blocker, p_blocked) on conflict do nothing;
  return 'blocked';
end;
$$;

-- 対照：わざと逆の順（募集 → 利用者）に取る。zz_verify_apply とデッドロックになり得る
create function public.zz_verify_bad_order(p_user integer, p_event integer)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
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
$$;

revoke all on function public.zz_verify_apply(integer, integer) from public, anon, authenticated, service_role;
revoke all on function public.zz_verify_approve(integer, integer) from public, anon, authenticated, service_role;
revoke all on function public.zz_verify_block(integer, integer) from public, anon, authenticated, service_role;
revoke all on function public.zz_verify_bad_order(integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.zz_verify_apply(integer, integer) to anon;
grant execute on function public.zz_verify_approve(integer, integer) to anon;
grant execute on function public.zz_verify_block(integer, integer) to anon;
grant execute on function public.zz_verify_bad_order(integer, integer) to anon;
