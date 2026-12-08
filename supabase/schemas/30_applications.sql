-- =====================================================================
-- 30_applications.sql：申請（event_participants）の関数・ポリシー・トリガー
-- （docs/13 の PR 4、docs/06 の4-5・5-0・5-1・5-2・5-4・5-10・5-12・6-4・6-5・14-2・14-3）
--
-- - 入口は public（SECURITY INVOKER）、処理本体と判定は private（SECURITY DEFINER）。docs/13 の2-4 の B
-- - 決定済みのルール：満員でも申請できる（pending）／満員で承認するときは定員を1増やす（100まで）／
--   開催開始後は申請・承認・却下・取り消し・キャンセル・取り下げができない／主催者は自分の募集に申請できない
--   【2026-11-26 ユーザーの決定】
-- - ロックの順（5-0）：回数の勧告的ロック → users（操作者と相手、ID の小さい順、FOR SHARE）
--   → events（FOR NO KEY UPDATE）→ event_participants（FOR UPDATE）。
--   相手の ID は、変わらない列（event_participants の event_id・host_id・user_id）からロックの前に求める
-- - 時刻はロックの後の private.clock_now() で比べる（5-0）
-- - ブロック（PR 6）は申請だけを断り、承認は断らない（11の3-1）。通知（PR 7）は同じトランザクションで作る
--   （private.assert_counterpart_available・private.notify_application）
-- - 取り消しの理由（revoke_reason）は記録するが、参加者には見せない（表の SELECT の権限を与えず、関数も返さない）
-- =====================================================================


-- ---------------------------------------------------------------------
-- 相手の事情による拒否（5-0・5-3）。相手が利用中の一般ユーザーでなければ counterpart_unavailable。
-- 判定は private.is_counterpart_available（03_common.sql。双方向のブロックを含む）。同じコードにまとめる（Q-20）。
-- 自分で確かめられる条件（期限・定員・回数など）をすべて調べた後に呼ぶ（5-0）
-- ---------------------------------------------------------------------
create function private.assert_counterpart_available(p_self uuid, p_other uuid)
  returns void
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
begin
  if not private.is_counterpart_available(p_self, p_other) then
    raise exception using errcode = 'P0001', message = 'counterpart_unavailable';
  end if;
end;
$$;

revoke all on function private.assert_counterpart_available(uuid, uuid) from public, anon, authenticated, service_role;

-- 申請の通知（5-13、PR 7）。業務処理と同じトランザクションで作る（dedupe_key は participant:<ID>:<種類>）。
-- 種類：applied（主催者へ）・approved・rejected・revoked（申請者へ）・cancelled（主催者へ）。
-- 取り下げ（retracted）は通知しない（Q-15）。取り消しの理由は通知に入れない
create function private.notify_application(p_participant_id uuid, p_kind text)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_app public.event_participants;
begin
  select * into strict v_app from public.event_participants as ep where ep.id = p_participant_id;
  perform private.create_notification(
    case when p_kind in ('applied', 'cancelled') then v_app.host_id else v_app.user_id end,
    case p_kind
      when 'applied' then 'application_received'
      when 'cancelled' then 'participation_cancelled'
      when 'revoked' then 'approval_revoked'
      when 'approved' then 'application_approved'
      when 'rejected' then 'application_rejected'
    end,
    v_app.event_id,
    v_app.id,
    'participant:' || v_app.id || ':' || p_kind
  );
end;
$$;

revoke all on function private.notify_application(uuid, text) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- トリガー（4-5）
-- 状態の変化は図のとおりだけ：(新規) → pending、pending → approved・rejected・retracted、
-- approved → cancelled・revoked。運営者が手で変える場合の誤りも防ぐ。
-- 一度設定した日時・理由・hidden_by_user_at は変えない
-- ---------------------------------------------------------------------
create function private.check_participant_insert()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  if new.status <> 'pending' or new.hidden_by_user_at is not null then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$$;

revoke all on function private.check_participant_insert() from public, anon, authenticated, service_role;

create function private.check_participant_change()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  if new.status is distinct from old.status and (old.status, new.status) not in (
    ('pending', 'approved'), ('pending', 'rejected'), ('pending', 'retracted'),
    ('approved', 'cancelled'), ('approved', 'revoked')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  if (old.decided_at is not null and new.decided_at is distinct from old.decided_at)
    or (old.cancelled_at is not null and new.cancelled_at is distinct from old.cancelled_at)
    or (old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at)
    or (old.revoke_reason is not null and new.revoke_reason is distinct from old.revoke_reason)
    or (old.retracted_at is not null and new.retracted_at is distinct from old.retracted_at)
    or (old.hidden_by_user_at is not null and new.hidden_by_user_at is distinct from old.hidden_by_user_at)
  then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$$;

revoke all on function private.check_participant_change() from public, anon, authenticated, service_role;

create trigger event_participants_insert_check
  before insert on public.event_participants
  for each row execute function private.check_participant_insert();

create trigger event_participants_status_change
  before update on public.event_participants
  for each row execute function private.check_participant_change();

create trigger event_participants_immutable
  before update on public.event_participants
  for each row execute function private.forbid_immutable_columns(
    'id', 'event_id', 'host_id', 'user_id', 'attempt_no', 'applied_at'
  );

create trigger event_participants_updated_at
  before update on public.event_participants
  for each row execute function private.set_updated_at();


-- ---------------------------------------------------------------------
-- RLS（06の6-4、DB-19）
-- 自分の申請、または自分が主催する非表示でない募集への申請。どちらも利用中（active）だけ。
-- 列：revoke_reason・hidden_by_user_at は SELECT の権限を与えない（02_grants.sql）
-- ---------------------------------------------------------------------

-- 募集が非表示でないか（event_participants の RLS）
create function private.is_event_unhidden(p_event_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select exists (
    select 1 from public.events as e where e.id = p_event_id and e.hidden_at is null
  );
$$;

revoke all on function private.is_event_unhidden(uuid) from public, anon, authenticated, service_role;
grant execute on function private.is_event_unhidden(uuid) to authenticated;

create policy event_participants_select_own_or_host
  on public.event_participants
  for select
  to authenticated
  using (
    (select private.is_active_user())
    and (
      user_id = (select auth.uid())
      or (host_id = (select auth.uid()) and private.is_event_unhidden(event_id))
    )
  );


-- ---------------------------------------------------------------------
-- apply_to_event（06の6-5、5-1・5-2・5-10・14-2）：ログイン済みの一般ユーザー（プロフィールあり）
-- 1. 回数の勧告的ロック → users（自分と主催者、ID の順、FOR SHARE）→ 共通の検証 → events（FOR NO KEY UPDATE）
-- 2. 非表示・ない募集は event_not_found。主催者自身は own_event。中止・開始後は event_closed
--    （満員でも受け付ける【2026-11-26 ユーザーの決定】）
-- 3. 過去の申請：有効な申請があれば already_applied、却下・取り消しの記録があれば reapply_not_allowed、
--    合計3回に達していれば application_limit（Q-14）
-- 4. 直近24時間の申請が上限（20件）なら rate_limited（取り下げ・キャンセルしても減らない）
-- 5. 相手の事情（主催者が利用中でない・双方向のブロック）は counterpart_unavailable
-- 6. attempt_no は過去の申請数＋1。部分一意インデックスに反したら already_applied（5-2）
-- ---------------------------------------------------------------------
create function private.apply_to_event(p_event_id uuid)
  returns uuid
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_host uuid;
  v_event public.events;
  v_now timestamptz;
  v_attempts integer;
  v_id uuid;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  perform private.lock_rate_limit('apply_to_event', v_uid);

  -- 主催者（変わらない列）をロックの前に求める
  select e.host_id into v_host from public.events as e where e.id = p_event_id;

  perform 1 from public.users as u
  where u.id in (v_uid, v_host)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = p_event_id
  for no key update;
  if not found or v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'event_not_found';
  end if;
  if v_event.host_id = v_uid then
    raise exception using errcode = 'P0001', message = 'own_event';
  end if;

  v_now := private.clock_now();
  if v_event.status = 'cancelled' or v_now >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  if exists (
    select 1 from public.event_participants as ep
    where ep.event_id = v_event.id and ep.user_id = v_uid and ep.status in ('pending', 'approved')
  ) then
    raise exception using errcode = 'P0001', message = 'already_applied';
  end if;
  if exists (
    select 1 from public.event_participants as ep
    where ep.event_id = v_event.id and ep.user_id = v_uid and ep.status in ('rejected', 'revoked')
  ) then
    raise exception using errcode = 'P0001', message = 'reapply_not_allowed';
  end if;
  select count(*) into v_attempts
  from public.event_participants as ep
  where ep.event_id = v_event.id and ep.user_id = v_uid;
  if v_attempts >= 3 then
    raise exception using errcode = 'P0001', message = 'application_limit';
  end if;

  if (
    select count(*) from public.event_participants as ep
    where ep.user_id = v_uid and ep.applied_at > v_now - interval '24 hours'
  ) >= private.rate_limit_of('apply_to_event') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  perform private.assert_counterpart_available(v_uid, v_event.host_id);

  begin
    insert into public.event_participants (event_id, host_id, user_id, attempt_no, status, applied_at)
    values (v_event.id, v_event.host_id, v_uid, v_attempts + 1, 'pending', private.clock_now())
    returning id into v_id;
  exception
    when unique_violation then
      raise exception using errcode = 'P0001', message = 'already_applied';
  end;

  perform private.notify_application(v_id, 'applied');
  return v_id;
end;
$$;

revoke all on function private.apply_to_event(uuid) from public, anon, authenticated, service_role;
grant execute on function private.apply_to_event(uuid) to authenticated;

create function public.apply_to_event(p_event_id uuid)
  returns uuid
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.apply_to_event(p_event_id);
$$;

revoke all on function public.apply_to_event(uuid) from public, anon, authenticated, service_role;
grant execute on function public.apply_to_event(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- 主催者の操作の共通部分（承認・却下・承認の取り消し）
-- 申請を見つけ、users（主催者と申請者）→ events → 申請の順にロックし、募集の状態を確かめる。
-- ない・自分の募集でない・募集が非表示は、どれも application_not_found（他人の申請があるかを知らせない。DB-19）。
-- 中止・開始後は event_closed（ロックの後の private.clock_now() で比べる）。ロックした申請の行を返す
-- ---------------------------------------------------------------------
create function private.lock_application_as_host(p_participant_id uuid)
  returns public.event_participants
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_ref public.event_participants;
  v_event public.events;
  v_app public.event_participants;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  select * into v_ref from public.event_participants as ep where ep.id = p_participant_id;
  if not found or v_ref.host_id <> v_uid then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  perform 1 from public.users as u
  where u.id in (v_uid, v_ref.user_id)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = v_ref.event_id
  for no key update;
  if v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  if v_event.status = 'cancelled' or private.clock_now() >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id
  for update;
  return v_app;
end;
$$;

revoke all on function private.lock_application_as_host(uuid) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- approve_application（06の6-5、5-1）：主催者
-- 承認済み人数はロックの後に別の文で数える。定員に達しているときは、p_new_capacity が
-- 「今の定員＋1」で100以下のときだけ、定員を1増やして承認する【2026-11-26 ユーザーの決定】。
-- 指定がない・一致しないときは capacity_full、定員が100のときは capacity_max。
-- 定員に達していないときは、指定があっても定員を変えない（その間にキャンセルがあった場合など）。
-- 申請者が利用中でなければ counterpart_unavailable（5-1 の手順1）
-- 定員を増やしたか（capacity_increased）と、承認した後の定員（capacity）を1行で返す。
-- 画面はこれで通知を出し分ける（増やす指定をしても、空きができていれば増やさない）【2026-12-08 ユーザーの決定】
-- ---------------------------------------------------------------------
create function private.approve_application(p_participant_id uuid, p_new_capacity integer)
  returns table (capacity_increased boolean, capacity integer)
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_app public.event_participants;
  v_event public.events;
  v_now timestamptz;
  v_approved bigint;
  v_increase boolean := false;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  select * into v_event from public.events as e where e.id = v_app.event_id;
  v_now := private.clock_now();

  if v_app.status <> 'pending' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  v_approved := private.approved_count(v_event.id);
  if v_approved >= v_event.capacity then
    if v_event.capacity >= 100 then
      raise exception using errcode = 'P0001', message = 'capacity_max';
    end if;
    if p_new_capacity is distinct from v_event.capacity + 1 then
      raise exception using errcode = 'P0001', message = 'capacity_full';
    end if;
    v_increase := true;
  end if;

  -- すでにある申請はブロックの影響を受けない（11の3-1）。申請者が利用中かだけを判定する
  if not exists (
    select 1 from public.users as u
    where u.id = v_app.user_id and u.status = 'active' and u.role = 'user'
  ) then
    raise exception using errcode = 'P0001', message = 'counterpart_unavailable';
  end if;

  if v_increase then
    update public.events set capacity = v_event.capacity + 1 where id = v_event.id;
  end if;

  update public.event_participants
  set status = 'approved', decided_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'approved');

  return query select v_increase, case when v_increase then v_event.capacity + 1 else v_event.capacity end;
end;
$$;

revoke all on function private.approve_application(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function private.approve_application(uuid, integer) to authenticated;

create function public.approve_application(p_participant_id uuid, p_new_capacity integer default null)
  returns table (capacity_increased boolean, capacity integer)
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select * from private.approve_application(p_participant_id, p_new_capacity);
$$;

revoke all on function public.approve_application(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.approve_application(uuid, integer) to authenticated;


-- ---------------------------------------------------------------------
-- reject_application（06の6-5）：主催者。pending だけ
-- ---------------------------------------------------------------------
create function private.reject_application(p_participant_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  v_now := private.clock_now();

  if v_app.status <> 'pending' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'rejected', decided_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'rejected');
end;
$$;

revoke all on function private.reject_application(uuid) from public, anon, authenticated, service_role;
grant execute on function private.reject_application(uuid) to authenticated;

create function public.reject_application(p_participant_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.reject_application(p_participant_id);
$$;

revoke all on function public.reject_application(uuid) from public, anon, authenticated, service_role;
grant execute on function public.reject_application(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- revoke_approval（06の6-5、5-1）：主催者。approved だけ。理由が必須（選択肢は 01_tables.sql の CHECK、11の3-3）。
-- 理由は記録するが、参加者には見せない
-- ---------------------------------------------------------------------
create function private.revoke_approval(p_participant_id uuid, p_reason text)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_host(p_participant_id);
  v_now := private.clock_now();

  if v_app.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  begin
    update public.event_participants
    set status = 'revoked', revoked_at = v_now, revoke_reason = p_reason
    where id = v_app.id;
  exception
    when check_violation then
      raise exception using errcode = 'P0001', message = 'invalid_reason';
  end;

  perform private.notify_application(v_app.id, 'revoked');
end;
$$;

revoke all on function private.revoke_approval(uuid, text) from public, anon, authenticated, service_role;
grant execute on function private.revoke_approval(uuid, text) to authenticated;

create function public.revoke_approval(p_participant_id uuid, p_reason text)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.revoke_approval(p_participant_id, p_reason);
$$;

revoke all on function public.revoke_approval(uuid, text) from public, anon, authenticated, service_role;
grant execute on function public.revoke_approval(uuid, text) to authenticated;


-- ---------------------------------------------------------------------
-- 申請者の操作の共通部分（キャンセル・取り下げ）
-- ない・自分の申請でないは application_not_found。中止・非表示・開始後の募集は event_closed（14-3）
-- ---------------------------------------------------------------------
create function private.lock_application_as_applicant(p_participant_id uuid)
  returns public.event_participants
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_ref public.event_participants;
  v_event public.events;
  v_app public.event_participants;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  select * into v_ref from public.event_participants as ep where ep.id = p_participant_id;
  if not found or v_ref.user_id <> v_uid then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  perform 1 from public.users as u
  where u.id in (v_uid, v_ref.host_id)
  order by u.id
  for share;
  perform private.require_member(true);

  select * into v_event
  from public.events as e
  where e.id = v_ref.event_id
  for no key update;

  if v_event.hidden_at is not null or v_event.status = 'cancelled' or private.clock_now() >= v_event.starts_at then
    raise exception using errcode = 'P0001', message = 'event_closed';
  end if;

  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id
  for update;
  return v_app;
end;
$$;

revoke all on function private.lock_application_as_applicant(uuid) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- cancel_participation（06の6-5）：本人。approved だけ。主催者に通知する（PR 7）
-- ---------------------------------------------------------------------
create function private.cancel_participation(p_participant_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_applicant(p_participant_id);
  v_now := private.clock_now();

  if v_app.status <> 'approved' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'cancelled', cancelled_at = v_now
  where id = v_app.id;

  perform private.notify_application(v_app.id, 'cancelled');
end;
$$;

revoke all on function private.cancel_participation(uuid) from public, anon, authenticated, service_role;
grant execute on function private.cancel_participation(uuid) to authenticated;

create function public.cancel_participation(p_participant_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.cancel_participation(p_participant_id);
$$;

revoke all on function public.cancel_participation(uuid) from public, anon, authenticated, service_role;
grant execute on function public.cancel_participation(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- retract_application（06の6-5）：本人。pending だけ。通知しない（Q-15）
-- ---------------------------------------------------------------------
create function private.retract_application(p_participant_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_app public.event_participants;
  v_now timestamptz;
begin
  v_app := private.lock_application_as_applicant(p_participant_id);
  v_now := private.clock_now();

  if v_app.status <> 'pending' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update public.event_participants
  set status = 'retracted', retracted_at = v_now
  where id = v_app.id;
end;
$$;

revoke all on function private.retract_application(uuid) from public, anon, authenticated, service_role;
grant execute on function private.retract_application(uuid) to authenticated;

create function public.retract_application(p_participant_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.retract_application(p_participant_id);
$$;

revoke all on function public.retract_application(uuid) from public, anon, authenticated, service_role;
grant execute on function public.retract_application(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- hide_my_participation（06の4-5、docs/13 の PR 4）：本人。「応募一覧」から削除する【2026-11-30 ユーザーの決定】
-- 削除できるのは rejected・cancelled・retracted・revoked と、終了・中止・非表示の募集の行。
-- 承認待ち・承認済みは、募集が終わるまで not_hideable。ない・他人の行・削除済みは application_not_found。
-- 行は消さず hidden_by_user_at を設定する（戻さない）。主催者の応募者一覧・回数の数え方は変えない
-- ---------------------------------------------------------------------
create function private.hide_my_participation(p_participant_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := private.require_user_read();
  v_app public.event_participants;
  v_event public.events;
  v_now timestamptz;
begin
  select * into v_app
  from public.event_participants as ep
  where ep.id = p_participant_id and ep.user_id = v_uid
  for update;
  if not found or v_app.hidden_by_user_at is not null then
    raise exception using errcode = 'P0001', message = 'application_not_found';
  end if;

  select * into v_event from public.events as e where e.id = v_app.event_id;
  v_now := private.clock_now();
  if not (
    v_app.status in ('rejected', 'cancelled', 'retracted', 'revoked')
    or v_event.hidden_at is not null
    or v_event.status = 'cancelled'
    or v_now > v_event.ends_at
  ) then
    raise exception using errcode = 'P0001', message = 'not_hideable';
  end if;

  update public.event_participants
  set hidden_by_user_at = v_now
  where id = v_app.id;
end;
$$;

revoke all on function private.hide_my_participation(uuid) from public, anon, authenticated, service_role;
grant execute on function private.hide_my_participation(uuid) to authenticated;

create function public.hide_my_participation(p_participant_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.hide_my_participation(p_participant_id);
$$;

revoke all on function public.hide_my_participation(uuid) from public, anon, authenticated, service_role;
grant execute on function public.hide_my_participation(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- list_event_applicants（06の6-5、SD-08）：その募集の主催者（SCR-008）
-- 非表示の募集・ない募集・他人の募集は event_not_found（DB-19）。中止・終了の募集は返す。
-- 申請者ごとに今の行（最新の attempt_no）だけを返す（14-2「今の行の状態と日時だけ」）。
-- 公開項目は get_profiles と同じ範囲（年代は生年月日から計算し、生年月日は返さない）。
-- 取り消しの理由・本人が一覧から削除したかは返さない。ほかの募集での申請は返さない
-- ---------------------------------------------------------------------
create function private.list_event_applicants(p_event_id uuid, p_limit integer, p_offset integer)
  returns table (
    participant_id uuid,
    user_id uuid,
    status text,
    applied_at timestamptz,
    decided_at timestamptz,
    nickname text,
    experience_level text,
    bio text,
    gender text,
    age_group text,
    is_withdrawn boolean,
    capacity integer,
    approved_count bigint,
    can_approve boolean,
    can_reject boolean,
    total_count bigint
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_uid uuid := private.require_user_read();
  v_event public.events;
  v_approved bigint;
  v_open boolean;
begin
  if p_limit is null or p_limit < 1 or p_limit > 100 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;

  select * into v_event from public.events as e where e.id = p_event_id and e.host_id = v_uid;
  if not found or v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'event_not_found';
  end if;

  v_approved := private.approved_count(v_event.id);
  v_open := v_event.status <> 'cancelled' and private.clock_now() < v_event.starts_at;

  return query
    with latest as (
      select distinct on (ep.user_id) ep.*
      from public.event_participants as ep
      where ep.event_id = v_event.id
      order by ep.user_id, ep.attempt_no desc
    )
    select
      l.id,
      l.user_id,
      l.status,
      l.applied_at,
      l.decided_at,
      p.nickname,
      p.experience_level,
      p.bio,
      p.gender,
      private.age_group_of(b.birthdate),
      u.status in ('withdrawing', 'withdrawn'),
      v_event.capacity,
      v_approved,
      v_open and l.status = 'pending' and (v_approved < v_event.capacity or v_event.capacity < 100),
      v_open and l.status = 'pending',
      count(*) over ()
    from latest as l
    join public.users as u on u.id = l.user_id
    left join public.profiles as p on p.user_id = l.user_id
    left join private.user_birthdates as b on b.user_id = l.user_id
    order by l.applied_at, l.id
    limit p_limit
    offset p_offset;
end;
$$;

revoke all on function private.list_event_applicants(uuid, integer, integer) from public, anon, authenticated, service_role;
grant execute on function private.list_event_applicants(uuid, integer, integer) to authenticated;

create function public.list_event_applicants(p_event_id uuid, p_limit integer default 100, p_offset integer default 0)
  returns table (
    participant_id uuid,
    user_id uuid,
    status text,
    applied_at timestamptz,
    decided_at timestamptz,
    nickname text,
    experience_level text,
    bio text,
    gender text,
    age_group text,
    is_withdrawn boolean,
    capacity integer,
    approved_count bigint,
    can_approve boolean,
    can_reject boolean,
    total_count bigint
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.list_event_applicants(p_event_id, p_limit, p_offset);
$$;

revoke all on function public.list_event_applicants(uuid, integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.list_event_applicants(uuid, integer, integer) to authenticated;


-- ---------------------------------------------------------------------
-- get_my_participations（06の6-5）：本人。1回50件まで
-- 募集ごとに今の行（最新の attempt_no）だけを、開催日時・ID の順に返す（14-2）。
-- 本人が一覧から削除した行（hidden_by_user_at）は返さない【2026-11-30 ユーザーの決定】。
-- 非表示の募集は、非表示であることと開催日時だけ（5-12）。取り消しの理由は返さない
-- ---------------------------------------------------------------------
create function private.get_my_participations(p_limit integer, p_offset integer)
  returns table (
    participant_id uuid,
    event_id uuid,
    status text,
    applied_at timestamptz,
    decided_at timestamptz,
    cancelled_at timestamptz,
    revoked_at timestamptz,
    retracted_at timestamptz,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    state text,
    can_reapply boolean,
    can_hide boolean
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
    with latest as (
      select distinct on (ep.event_id) ep.*
      from public.event_participants as ep
      where ep.user_id = v_uid
      order by ep.event_id, ep.attempt_no desc
    )
    select
      l.id,
      l.event_id,
      l.status,
      l.applied_at,
      l.decided_at,
      l.cancelled_at,
      l.revoked_at,
      l.retracted_at,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      case when e.hidden_at is null then private.event_state(
        e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), v_now
      ) end,
      e.hidden_at is null and e.status <> 'cancelled' and v_now < e.starts_at
        and l.status in ('cancelled', 'retracted') and l.attempt_no < 3,
      l.status in ('rejected', 'cancelled', 'retracted', 'revoked')
        or e.hidden_at is not null or e.status = 'cancelled' or v_now > e.ends_at
    from latest as l
    join public.events as e on e.id = l.event_id
    where l.hidden_by_user_at is null
    order by e.starts_at, e.id
    limit p_limit
    offset p_offset;
end;
$$;

revoke all on function private.get_my_participations(integer, integer) from public, anon, authenticated, service_role;
grant execute on function private.get_my_participations(integer, integer) to authenticated;

create function public.get_my_participations(p_limit integer default 50, p_offset integer default 0)
  returns table (
    participant_id uuid,
    event_id uuid,
    status text,
    applied_at timestamptz,
    decided_at timestamptz,
    cancelled_at timestamptz,
    revoked_at timestamptz,
    retracted_at timestamptz,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    state text,
    can_reapply boolean,
    can_hide boolean
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.get_my_participations(p_limit, p_offset);
$$;

revoke all on function public.get_my_participations(integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.get_my_participations(integer, integer) to authenticated;
