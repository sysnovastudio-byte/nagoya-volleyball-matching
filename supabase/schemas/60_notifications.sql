-- =====================================================================
-- 60_notifications.sql：通知（notifications）の関数・ポリシー
-- （docs/13 の PR 7、docs/06 の4-11・5-13・6-4・6-5・14-6、docs/12 の SCR-012）
--
-- - 入口は public（SECURITY INVOKER）、処理本体は private（SECURITY DEFINER）。docs/13 の2-4 の B
-- - 通知を作るのは各業務処理（private.notify_application・private.notify_event → private.create_notification）。
--   利用者は直接作れない。種類は SCR-012 の7つ。メッセージは通知しない【2026-12-02 ユーザーの決定】
-- - 本人の通知だけ・利用中（active）だけ。未登録（profiles なし）も読める（SCR-012）
-- - 削除は deleted_at を設定して隠す（行を残し、同じ出来事で作り直さない。4-11）
-- - 作成から90日を過ぎた通知は返さず、数えない（行の削除は PR 9 の purge_expired）
-- - 非表示の募集は開催日時だけを返す（5-12）。取り消しの理由は返さない
-- =====================================================================


-- 本人の通知だけ（削除したものを除く）。利用中（active）だけ
create policy notifications_select_own
  on public.notifications
  for select
  to authenticated
  using (
    (select private.is_active_user())
    and user_id = (select auth.uid())
    and deleted_at is null
  );


-- ---------------------------------------------------------------------
-- get_my_notifications（06の6-5、SD-04）：本人。1回50件まで、新しい順。90日以内だけ
-- 募集は非表示なら開催日時だけ（ID・タイトルを返さない）。
-- 申請者（参加申請・キャンセルを受け取る主催者に示す人）は公開項目と年代だけ（get_profiles と同じ範囲）
-- ---------------------------------------------------------------------
create function private.get_my_notifications(p_limit integer, p_offset integer)
  returns table (
    id uuid,
    type text,
    event_id uuid,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    participant_id uuid,
    applicant_user_id uuid,
    applicant_nickname text,
    applicant_age_group text,
    applicant_is_withdrawn boolean,
    is_read boolean,
    created_at timestamptz
  )
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
#variable_conflict use_column
declare
  v_uid uuid := private.require_user_read();
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_offset is null or p_offset < 0 then
    raise exception using errcode = 'P0001', message = 'invalid_paging';
  end if;

  return query
    select
      n.id,
      n.type,
      case when e.hidden_at is null then e.id end,
      e.hidden_at is not null,
      case when e.hidden_at is null then e.title end,
      e.starts_at,
      e.ends_at,
      case when e.hidden_at is null then n.participant_id end,
      au.id,
      p.nickname,
      private.age_group_of(b.birthdate),
      au.status in ('withdrawing', 'withdrawn'),
      n.read_at is not null,
      n.created_at
    from public.notifications as n
    join public.events as e on e.id = n.event_id
    left join public.event_participants as ep on ep.id = n.participant_id
    left join public.users as au on au.id = ep.user_id and ep.user_id <> v_uid and e.hidden_at is null
    left join public.profiles as p on p.user_id = au.id
    left join private.user_birthdates as b on b.user_id = au.id
    where n.user_id = v_uid
      and n.deleted_at is null
      and n.created_at > now() - interval '90 days'
    order by n.created_at desc, n.id
    limit p_limit
    offset p_offset;
end;
$$;

revoke all on function private.get_my_notifications(integer, integer) from public, anon, authenticated, service_role;
grant execute on function private.get_my_notifications(integer, integer) to authenticated;

create function public.get_my_notifications(p_limit integer default 50, p_offset integer default 0)
  returns table (
    id uuid,
    type text,
    event_id uuid,
    is_hidden boolean,
    title text,
    starts_at timestamptz,
    ends_at timestamptz,
    participant_id uuid,
    applicant_user_id uuid,
    applicant_nickname text,
    applicant_age_group text,
    applicant_is_withdrawn boolean,
    is_read boolean,
    created_at timestamptz
  )
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.get_my_notifications(p_limit, p_offset);
$$;

revoke all on function public.get_my_notifications(integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.get_my_notifications(integer, integer) to authenticated;


-- ---------------------------------------------------------------------
-- count_unread_notifications（SCR-012 の「未読の数」）：本人。削除した通知と90日を過ぎた通知は数えない
-- ---------------------------------------------------------------------
create function private.count_unread_notifications()
  returns integer
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select count(*)::integer
  from public.notifications as n
  where n.user_id = private.require_user_read()
    and n.read_at is null
    and n.deleted_at is null
    and n.created_at > now() - interval '90 days';
$$;

revoke all on function private.count_unread_notifications() from public, anon, authenticated, service_role;
grant execute on function private.count_unread_notifications() to authenticated;

create function public.count_unread_notifications()
  returns integer
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.count_unread_notifications();
$$;

revoke all on function public.count_unread_notifications() from public, anon, authenticated, service_role;
grant execute on function public.count_unread_notifications() to authenticated;


-- ---------------------------------------------------------------------
-- mark_notifications_read（06の6-5、SCR-012）：本人。自分の未読の通知をすべて既読にする（read_at だけを変える）
-- ---------------------------------------------------------------------
create function private.mark_notifications_read()
  returns void
  language sql
  volatile
  security definer
  set search_path = ''
as $$
  update public.notifications as n
  set read_at = now()
  where n.user_id = private.require_user_read()
    and n.read_at is null;
$$;

revoke all on function private.mark_notifications_read() from public, anon, authenticated, service_role;
grant execute on function private.mark_notifications_read() to authenticated;

create function public.mark_notifications_read()
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.mark_notifications_read();
$$;

revoke all on function public.mark_notifications_read() from public, anon, authenticated, service_role;
grant execute on function public.mark_notifications_read() to authenticated;


-- ---------------------------------------------------------------------
-- delete_notification（docs/13 の PR 7）：本人。deleted_at を設定して隠す（行は残す。4-11）。
-- ない・他人の・削除済みの通知は notification_not_found（他人の通知があるかを知らせない）
-- ---------------------------------------------------------------------
create function private.delete_notification(p_notification_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := private.require_user_read();
begin
  update public.notifications as n
  set deleted_at = now()
  where n.id = p_notification_id and n.user_id = v_uid and n.deleted_at is null;
  if not found then
    raise exception using errcode = 'P0001', message = 'notification_not_found';
  end if;
end;
$$;

revoke all on function private.delete_notification(uuid) from public, anon, authenticated, service_role;
grant execute on function private.delete_notification(uuid) to authenticated;

create function public.delete_notification(p_notification_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.delete_notification(p_notification_id);
$$;

revoke all on function public.delete_notification(uuid) from public, anon, authenticated, service_role;
grant execute on function public.delete_notification(uuid) to authenticated;
