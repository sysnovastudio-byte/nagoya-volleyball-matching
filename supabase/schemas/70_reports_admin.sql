-- =====================================================================
-- 70_reports_admin.sql：通報（reports）・管理（moderation_actions）の関数・トリガーと、管理者の権限の付け方の守り
-- （docs/13 の PR 8、docs/06 の4-1・4-10・4-12・5-9・6-3・6-4・6-5・8-4・14-5・14-6・14-7、docs/11 の4-1〜4-5）
--
-- - 入口は public（SECURITY INVOKER）、処理本体は private（SECURITY DEFINER）。docs/13 の2-4 の B
-- - reports・moderation_actions は private の表。どのロールにも権限を与えず、関数だけが読み書きする（6-4）。
--   通報者にも自分の通報を返さない（11の4-3）。通報した人と内容は相手に知らせない
-- - 管理者の関数（admin_*）は、毎回 private.require_admin（03_common.sql。aal2 を含む）で確かめる。
--   管理者は一般の操作（申請・送信・通報など）をできない（require_member・require_user_read が role = user を求める）
-- - MVP の範囲（14-5〜14-7、M-03・M-05・M-08・M-11）：メッセージは通報時の控えだけを見せる。非表示は募集だけで、
--   開催前なら同時に中止し、戻せない。停止では主催する開催前の募集を必ず中止する。閲覧の記録（監査）は作らない
-- - 管理者の権限は、運営者が DB の管理操作（SQL）で付け外しする。画面・関数からは変えられない（11の4-1）。
--   付けられる条件は下のトリガーで守る（手順は docs/11 の4-1）
-- =====================================================================


-- ---------------------------------------------------------------------
-- 管理者の権限の付け方（06の4-1、11の4-1）
-- - 行の追加（登録時のトリガー）では、role は常に user（handle_new_user）。ここでも user 以外を断る
-- - user → admin にできるのは、利用中で、確認済みの多要素認証（TOTP）があり、一般の利用の跡（プロフィール・
--   募集・申請・会話・通報・ブロック）がないアカウントだけ。多要素認証の登録より先に付けると、パスワードを知った人が
--   自分の認証アプリを登録して aal2 になれるため（4-1）
-- - admin → user（外す）は条件なし
-- - authenticated・service_role は users を更新する権限がなく、role を変える関数もないため、運営者（postgres）の
--   SQL だけがここを通る
-- ---------------------------------------------------------------------
create function private.check_user_role_change()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.role <> 'user' then
      raise exception using errcode = 'P0001', message = 'admin_not_allowed';
    end if;
    return new;
  end if;
  if new.role = 'admin' and old.role <> 'admin' and (
    new.status <> 'active'
    or not exists (
      select 1 from auth.mfa_factors as f
      where f.user_id = new.id and f.factor_type = 'totp' and f.status = 'verified'
    )
    or exists (select 1 from public.profiles as p where p.user_id = new.id)
    or exists (select 1 from public.events as e where e.host_id = new.id)
    or exists (select 1 from public.event_participants as ep where ep.user_id = new.id)
    or exists (select 1 from public.conversations as c where new.id in (c.host_id, c.inquirer_id))
    or exists (select 1 from private.reports as r where new.id in (r.reporter_id, r.subject_user_id))
    or exists (select 1 from public.blocks as b where new.id in (b.blocker_id, b.blocked_id))
  ) then
    raise exception using errcode = 'P0001', message = 'admin_not_allowed';
  end if;
  return new;
end;
$$;

revoke all on function private.check_user_role_change() from public, anon, authenticated, service_role;

create trigger users_role_change
  before insert or update of role on public.users
  for each row execute function private.check_user_role_change();


-- ---------------------------------------------------------------------
-- 通報・措置の表のトリガー（4-10・4-12）
-- 通報の状態：open → in_progress・dismissed、in_progress → resolved・dismissed だけ。
-- 終わった通報は戻せない（14-6）。対象・控え・補足は変えない（控えを消す処理は公開後に加える。14-6）
-- 措置の記録は追加だけ（更新・削除を断る。補足を消す処理は公開後。14-6）
-- ---------------------------------------------------------------------
create function private.check_report_change()
  returns trigger
  language plpgsql
  set search_path = ''
as $$
begin
  if new.status is distinct from old.status and (old.status, new.status) not in (
    ('open', 'in_progress'), ('open', 'dismissed'),
    ('in_progress', 'resolved'), ('in_progress', 'dismissed')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status_change';
  end if;
  return new;
end;
$$;

revoke all on function private.check_report_change() from public, anon, authenticated, service_role;

create trigger reports_status_change
  before update on private.reports
  for each row execute function private.check_report_change();

create trigger reports_immutable
  before update on private.reports
  for each row execute function private.forbid_immutable_columns(
    'id', 'reporter_id', 'subject_user_id', 'reported_user_id', 'event_id', 'message_id',
    'reason', 'detail', 'snapshot', 'snapshot_version', 'created_at'
  );

create trigger reports_updated_at
  before update on private.reports
  for each row execute function private.set_updated_at();

create trigger moderation_actions_append_only
  before update or delete on private.moderation_actions
  for each row execute function private.forbid_update();


-- ---------------------------------------------------------------------
-- 入力の確かめ（通報・措置で共通）
-- ---------------------------------------------------------------------

-- 理由の分類（11の4-3。措置の理由にも使う）
create function private.is_report_reason(p_reason text)
  returns boolean
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select p_reason is not null and p_reason in (
    'harassment', 'solicitation', 'false_information', 'dating',
    'dangerous_or_illegal', 'personal_information', 'other'
  );
$$;

revoke all on function private.is_report_reason(text) from public, anon, authenticated, service_role;

-- 補足・対応の記録・措置の補足：空（null）か、見える文字があり500文字まで
create function private.is_valid_note(p_note text)
  returns boolean
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select p_note is null or (private.has_visible_text(p_note) and char_length(p_note) <= 500);
$$;

revoke all on function private.is_valid_note(text) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- submit_report（06の6-5・4-10、11の4-3）：ログイン済みの一般ユーザー（未登録も可。SD-14）
-- 対象は利用者・募集・メッセージのどれか1つ（p_kind：user・event・message）。控えは DB 側で作る（住所・画像は含めない）。
-- メッセージは通報した1件の本文だけを控える（M-05）。
-- - 見られない・ない・退会した人（profiles なし。DB-30）・管理者・自分自身・自分のもの・当事者でない会話の
--   メッセージは、どれも report_target_not_found（ほかの人のものがあるかを知らせない）
-- - 同じ対象への対応が終わっていない通報があれば already_reported。1日（直近24時間）10件まで（rate_limited）
-- - 停止中・退会中・管理者は not_allowed（require_user_read）
-- ロック：回数の勧告的ロック → users（自分、FOR SHARE）（5-0）
-- ---------------------------------------------------------------------
create function private.submit_report(p_kind text, p_target_id uuid, p_reason text, p_detail text)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_subject uuid;
  v_snapshot jsonb;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;

  perform private.lock_rate_limit('submit_report', v_uid);
  perform 1 from public.users as u where u.id = v_uid for share;
  perform private.require_user_read();

  if p_kind is null or p_kind not in ('user', 'event', 'message') or p_target_id is null
    or not private.is_report_reason(p_reason) or not private.is_valid_note(p_detail)
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  if (
    select count(*) from private.reports as r
    where r.reporter_id = v_uid and r.created_at > clock_timestamp() - interval '24 hours'
  ) >= private.rate_limit_of('submit_report') then
    raise exception using errcode = 'P0001', message = 'rate_limited';
  end if;

  if p_kind = 'user' then
    select p.user_id, jsonb_build_object('kind', 'user', 'nickname', p.nickname, 'bio', p.bio)
    into v_subject, v_snapshot
    from public.profiles as p
    join public.users as u on u.id = p.user_id
    where p.user_id = p_target_id and u.role = 'user';
  elsif p_kind = 'event' then
    select e.host_id, jsonb_build_object('kind', 'event', 'title', e.title, 'description', e.description)
    into v_subject, v_snapshot
    from public.events as e
    where e.id = p_target_id
      and private.can_view_event(e.id, e.host_id, e.status, e.hidden_at, e.ends_at, v_uid);
  else
    select m.sender_id, jsonb_build_object('kind', 'message', 'body', m.body)
    into v_subject, v_snapshot
    from public.messages as m
    join public.conversations as c on c.id = m.conversation_id
    where m.id = p_target_id and v_uid in (c.host_id, c.inquirer_id);
  end if;

  if v_subject is null or v_subject = v_uid then
    raise exception using errcode = 'P0001', message = 'report_target_not_found';
  end if;

  begin
    insert into private.reports (
      reporter_id, subject_user_id, reported_user_id, event_id, message_id,
      reason, detail, status, snapshot, snapshot_version
    )
    values (
      v_uid, v_subject,
      case when p_kind = 'user' then p_target_id end,
      case when p_kind = 'event' then p_target_id end,
      case when p_kind = 'message' then p_target_id end,
      p_reason, p_detail, 'open', v_snapshot, 1
    );
  exception
    when unique_violation then
      raise exception using errcode = 'P0001', message = 'already_reported';
  end;
end;
$$;

revoke all on function private.submit_report(text, uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function private.submit_report(text, uuid, text, text) to authenticated;

create function public.submit_report(p_kind text, p_target_id uuid, p_reason text, p_detail text default null)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.submit_report(p_kind, p_target_id, p_reason, p_detail);
$$;

revoke all on function public.submit_report(text, uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.submit_report(text, uuid, text, text) to authenticated;


-- ---------------------------------------------------------------------
-- 管理者が見る形（内部用。呼び出し元の admin_* が require_admin で確かめる）
-- ---------------------------------------------------------------------

-- 利用者の状態。退会の手続き中も「退会した」と示す
create function private.admin_user_status(p_status text)
  returns text
  language sql
  immutable
  parallel safe
  set search_path = ''
as $$
  select case when p_status in ('withdrawing', 'withdrawn') then 'withdrawn' else p_status end;
$$;

revoke all on function private.admin_user_status(text) from public, anon, authenticated, service_role;

-- 募集の公開項目と状態（6-5 の admin_get_event）。終了・中止・非表示も含む。住所・参加者・人数は返さない（11の4-1）。
-- cancels_on_hide：今非表示にすると同時に中止になるか（開催開始前で中止していない。11の4-4）
create function private.admin_event_view(p_event_id uuid)
  returns jsonb
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select jsonb_build_object(
    'id', e.id,
    'title', e.title,
    'starts_at', e.starts_at,
    'ends_at', e.ends_at,
    'description', e.description,
    'host_nickname', p.nickname,
    'state', private.event_state(
      e.status, e.hidden_at, e.starts_at, e.ends_at, e.capacity, private.approved_count(e.id), clock_timestamp()
    ),
    'cancels_on_hide', e.hidden_at is null and e.status = 'open' and clock_timestamp() < e.starts_at
  )
  from public.events as e
  left join public.profiles as p on p.user_id = e.host_id
  where e.id = p_event_id;
$$;

revoke all on function private.admin_event_view(uuid) from public, anon, authenticated, service_role;

-- 通報された人のプロフィール。ニックネーム・経験レベル・自己紹介だけ（年代・性別・活動地域は返さない。11の4-1、SD-17）
create function private.admin_profile_view(p_user_id uuid)
  returns jsonb
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select jsonb_build_object('nickname', p.nickname, 'experience_level', p.experience_level, 'bio', p.bio)
  from public.profiles as p
  where p.user_id = p_user_id;
$$;

revoke all on function private.admin_profile_view(uuid) from public, anon, authenticated, service_role;

-- 利用停止で取り消すもの（5-9・14-5）。利用停止の関数と同じ条件で数える。
-- 開催開始前で、中止・非表示でない募集の、承認済み（キャンセル）・承認待ち（取り下げ）と、主催する募集（中止）
create function private.suspension_impact(p_user_id uuid, p_now timestamptz)
  returns jsonb
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select jsonb_build_object(
    'cancelled_participations', count(*) filter (where ep.status = 'approved'),
    'retracted_applications', count(*) filter (where ep.status = 'pending'),
    'cancelled_events', (
      select count(*) from public.events as he
      where he.host_id = p_user_id and he.status = 'open' and he.hidden_at is null and p_now < he.starts_at
    )
  )
  from public.event_participants as ep
  join public.events as e on e.id = ep.event_id
  where ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    and e.status = 'open' and e.hidden_at is null and p_now < e.starts_at;
$$;

revoke all on function private.suspension_impact(uuid, timestamptz) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- admin_list_reports（6-5、SD-06）：管理者。状態で絞り込む（null はすべて）。新しい順、1回50件まで。
-- 未対応の件数（open_count）は、絞り込みによらずすべての未対応を数える（追加-13）
-- ---------------------------------------------------------------------
create function private.admin_list_reports(p_status text, p_limit integer, p_offset integer)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
begin
  perform private.require_admin();
  if (p_status is not null and p_status not in ('open', 'in_progress', 'resolved', 'dismissed'))
    or p_limit is null or p_limit not between 1 and 50 or p_offset is null or p_offset < 0
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  return jsonb_build_object(
    'open_count', (select count(*) from private.reports as r where r.status = 'open'),
    'reports', coalesce((
      select jsonb_agg(x.item order by x.created_at desc, x.id)
      from (
        select r.id, r.created_at, jsonb_build_object(
          'id', r.id,
          'kind', case when r.reported_user_id is not null then 'user'
                       when r.event_id is not null then 'event' else 'message' end,
          'reason', r.reason,
          'status', r.status,
          'created_at', r.created_at,
          'subject_nickname', p.nickname
        ) as item
        from private.reports as r
        left join public.profiles as p on p.user_id = r.subject_user_id
        where p_status is null or r.status = p_status
        order by r.created_at desc, r.id
        limit p_limit offset p_offset
      ) as x
    ), '[]'::jsonb)
  );
end;
$$;

revoke all on function private.admin_list_reports(text, integer, integer) from public, anon, authenticated, service_role;
grant execute on function private.admin_list_reports(text, integer, integer) to authenticated;

create function public.admin_list_reports(p_status text default null, p_limit integer default 50, p_offset integer default 0)
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.admin_list_reports(p_status, p_limit, p_offset);
$$;

revoke all on function public.admin_list_reports(text, integer, integer) from public, anon, authenticated, service_role;
grant execute on function public.admin_list_reports(text, integer, integer) to authenticated;


-- ---------------------------------------------------------------------
-- admin_get_report（6-5）：管理者。通報の内容・控え・通報された人・今の対象（募集は admin_event_view、
-- 利用者は admin_profile_view）。ない場合は null。メッセージは控えだけ（M-05）。通報した人は返さない
-- ---------------------------------------------------------------------
create function private.admin_get_report(p_report_id uuid)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
begin
  perform private.require_admin();
  return (
    select jsonb_build_object(
      'id', r.id,
      'kind', case when r.reported_user_id is not null then 'user'
                   when r.event_id is not null then 'event' else 'message' end,
      'reason', r.reason,
      'status', r.status,
      'created_at', r.created_at,
      'subject_nickname', p.nickname,
      'detail', r.detail,
      'snapshot', r.snapshot,
      'handled_at', r.handled_at,
      'resolution_note', r.resolution_note,
      'subject', jsonb_build_object(
        'user_id', u.id, 'nickname', p.nickname, 'status', private.admin_user_status(u.status)
      ),
      'event', case when r.event_id is not null then private.admin_event_view(r.event_id) end,
      'profile', case when r.reported_user_id is not null then private.admin_profile_view(r.reported_user_id) end
    )
    from private.reports as r
    join public.users as u on u.id = r.subject_user_id
    left join public.profiles as p on p.user_id = r.subject_user_id
    where r.id = p_report_id
  );
end;
$$;

revoke all on function private.admin_get_report(uuid) from public, anon, authenticated, service_role;
grant execute on function private.admin_get_report(uuid) to authenticated;

create function public.admin_get_report(p_report_id uuid)
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.admin_get_report(p_report_id);
$$;

revoke all on function public.admin_get_report(uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_get_report(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- admin_get_reported_profile（6-5）：管理者。通報の ID を受け取り、その通報された人のプロフィールだけ。
-- 通報がない・退会した人は null
-- ---------------------------------------------------------------------
create function private.admin_get_reported_profile(p_report_id uuid)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
begin
  perform private.require_admin();
  return (
    select private.admin_profile_view(r.subject_user_id)
    from private.reports as r
    where r.id = p_report_id
  );
end;
$$;

revoke all on function private.admin_get_reported_profile(uuid) from public, anon, authenticated, service_role;
grant execute on function private.admin_get_reported_profile(uuid) to authenticated;

create function public.admin_get_reported_profile(p_report_id uuid)
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.admin_get_reported_profile(p_report_id);
$$;

revoke all on function public.admin_get_reported_profile(uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_get_reported_profile(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- admin_get_event（6-5）：管理者。募集の公開項目と状態（終了・中止・非表示も）。住所は返さない。ない場合は null
-- ---------------------------------------------------------------------
create function private.admin_get_event(p_event_id uuid)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
begin
  perform private.require_admin();
  return private.admin_event_view(p_event_id);
end;
$$;

revoke all on function private.admin_get_event(uuid) from public, anon, authenticated, service_role;
grant execute on function private.admin_get_event(uuid) to authenticated;

create function public.admin_get_event(p_event_id uuid)
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.admin_get_event(p_event_id);
$$;

revoke all on function public.admin_get_event(uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_get_event(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- admin_update_report_status（6-5・4-10）：管理者。in_progress・resolved・dismissed にする。
-- 順序はトリガーと同じ（終わった通報は戻せない。14-6）。対応した管理者を記録し、終えたときは日時も記録する。
-- p_note（対応の記録）は空でなければ書き換える。ない通報は report_not_found、順序に合わなければ invalid_status
-- ---------------------------------------------------------------------
create function private.admin_update_report_status(p_report_id uuid, p_status text, p_note text)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_report private.reports;
begin
  if p_status is null or p_status not in ('in_progress', 'resolved', 'dismissed')
    or not private.is_valid_note(p_note)
  then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into v_report from private.reports as r where r.id = p_report_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'report_not_found';
  end if;
  if (v_report.status, p_status) not in (
    ('open', 'in_progress'), ('open', 'dismissed'), ('in_progress', 'resolved'), ('in_progress', 'dismissed')
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  update private.reports
  set status = p_status,
    handled_by = v_admin,
    handled_at = case when p_status in ('resolved', 'dismissed') then clock_timestamp() end,
    resolution_note = coalesce(p_note, resolution_note)
  where id = v_report.id;
end;
$$;

revoke all on function private.admin_update_report_status(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function private.admin_update_report_status(uuid, text, text) to authenticated;

create function public.admin_update_report_status(p_report_id uuid, p_status text, p_note text default null)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.admin_update_report_status(p_report_id, p_status, p_note);
$$;

revoke all on function public.admin_update_report_status(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.admin_update_report_status(uuid, text, text) to authenticated;


-- ---------------------------------------------------------------------
-- admin_search_users（6-5）：管理者。ニックネームの部分一致（NFKC・小文字・見えない文字を除いて比べる。
-- 11の4-1）。1回20件まで。管理者・退会した人（profiles なし）は出ない。空の指定は invalid_argument
-- ---------------------------------------------------------------------
create function private.admin_search_users(p_nickname text)
  returns table (user_id uuid, nickname text, status text)
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
declare
  v_query text := private.normalize_nickname(p_nickname);
begin
  perform private.require_admin();
  if v_query is null or v_query = '' then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  return query
  select u.id, p.nickname, u.status
  from public.profiles as p
  join public.users as u on u.id = p.user_id
  where u.role = 'user' and u.status in ('active', 'suspended')
    and strpos(private.normalize_nickname(p.nickname), v_query) > 0
  order by p.nickname, u.id
  limit 20;
end;
$$;

revoke all on function private.admin_search_users(text) from public, anon, authenticated, service_role;
grant execute on function private.admin_search_users(text) to authenticated;

create function public.admin_search_users(p_nickname text)
  returns table (user_id uuid, nickname text, status text)
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.admin_search_users(p_nickname);
$$;

revoke all on function public.admin_search_users(text) from public, anon, authenticated, service_role;
grant execute on function public.admin_search_users(text) to authenticated;


-- ---------------------------------------------------------------------
-- admin_get_user（6-5、SD-03）：管理者。ID・ニックネーム・利用状態・措置の履歴（新しい順）。
-- 利用中の人にだけ、停止で取り消すものの件数（suspension_impact）も返す。ない ID・管理者は null
-- ---------------------------------------------------------------------
create function private.admin_get_user(p_user_id uuid)
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
begin
  perform private.require_admin();
  return (
    select jsonb_build_object(
      'user_id', u.id,
      'nickname', p.nickname,
      'status', private.admin_user_status(u.status),
      'actions', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', ma.id,
          'action', ma.action,
          'reason_code', ma.reason_code,
          'reason_note', ma.reason_note,
          'created_at', ma.created_at,
          'event_title', e.title
        ) order by ma.id desc)
        from private.moderation_actions as ma
        left join public.events as e on e.id = ma.event_id
        where ma.target_user_id = u.id
      ), '[]'::jsonb),
      'suspension_impact', case when u.status = 'active'
        then private.suspension_impact(u.id, clock_timestamp()) end
    )
    from public.users as u
    left join public.profiles as p on p.user_id = u.id
    where u.id = p_user_id and u.role = 'user'
  );
end;
$$;

revoke all on function private.admin_get_user(uuid) from public, anon, authenticated, service_role;
grant execute on function private.admin_get_user(uuid) to authenticated;

create function public.admin_get_user(p_user_id uuid)
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.admin_get_user(p_user_id);
$$;

revoke all on function public.admin_get_user(uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_get_user(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- admin_suspend_user（6-5・5-9・14-5、11の4-2）：管理者。理由の分類と補足が必須。p_report_id はきっかけの通報（任意。
-- その通報された人が対象と同じであること）。同じトランザクションで次を行う：
--   1. 措置（suspend）を記録し、状態を suspended にする
--   2. 開催開始前で中止・非表示でない募集への参加：承認済みはキャンセル（主催者へ参加のキャンセルを通知。理由は示さない）、
--      承認待ちは取り下げ（通知しない。Q-15）
--   3. 主催する開催開始前の募集を必ず中止する（M-03）。募集ごとに措置（cancel_event_by_suspension）を記録し、
--      承認待ち・承認済みの人へ中止を通知する（停止のことは示さない。通常の中止と同じ鍵）
-- 戻り値は取り消した件数。ない・管理者は user_not_found、利用中でなければ invalid_status（二重の停止も記録しない）
-- ロック：users（対象、FOR NO KEY UPDATE。通常の書き込みの完了を待つ）→ events（ID 順）→ event_participants（ID 順）（5-0）
-- ---------------------------------------------------------------------
create function private.admin_suspend_user(p_user_id uuid, p_reason_code text, p_reason_note text, p_report_id uuid)
  returns jsonb
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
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

  for v_row in
    select ep.id, ep.status
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    where ep.user_id = p_user_id and ep.status in ('pending', 'approved')
      and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at
    order by ep.id
    for update of ep
  loop
    if v_row.status = 'approved' then
      update public.event_participants set status = 'cancelled', cancelled_at = v_now where id = v_row.id;
      perform private.notify_application(v_row.id, 'cancelled');
    else
      update public.event_participants set status = 'retracted', retracted_at = v_now where id = v_row.id;
    end if;
  end loop;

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
$$;

revoke all on function private.admin_suspend_user(uuid, text, text, uuid) from public, anon, authenticated, service_role;
grant execute on function private.admin_suspend_user(uuid, text, text, uuid) to authenticated;

create function public.admin_suspend_user(
  p_user_id uuid,
  p_reason_code text,
  p_reason_note text,
  p_report_id uuid default null
)
  returns jsonb
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.admin_suspend_user(p_user_id, p_reason_code, p_reason_note, p_report_id);
$$;

revoke all on function public.admin_suspend_user(uuid, text, text, uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_suspend_user(uuid, text, text, uuid) to authenticated;


-- ---------------------------------------------------------------------
-- admin_unsuspend_user（6-5・5-9、11の4-2）：管理者。補足が必須。取り消した参加・中止した募集は戻さない。
-- ない・管理者は user_not_found、停止中でなければ invalid_status（二重の解除も記録しない）
-- ---------------------------------------------------------------------
create function private.admin_unsuspend_user(p_user_id uuid, p_reason_note text)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_target public.users;
begin
  if p_reason_note is null or not private.is_valid_note(p_reason_note) then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into v_target from public.users as u where u.id = p_user_id for no key update;
  if not found or v_target.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'user_not_found';
  end if;
  if v_target.status <> 'suspended' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  insert into private.moderation_actions (admin_id, target_user_id, action, reason_note)
  values (v_admin, p_user_id, 'unsuspend', p_reason_note);
  update public.users set status = 'active' where id = p_user_id;
end;
$$;

revoke all on function private.admin_unsuspend_user(uuid, text) from public, anon, authenticated, service_role;
grant execute on function private.admin_unsuspend_user(uuid, text) to authenticated;

create function public.admin_unsuspend_user(p_user_id uuid, p_reason_note text)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.admin_unsuspend_user(p_user_id, p_reason_note);
$$;

revoke all on function public.admin_unsuspend_user(uuid, text) from public, anon, authenticated, service_role;
grant execute on function public.admin_unsuspend_user(uuid, text) to authenticated;


-- ---------------------------------------------------------------------
-- admin_hide_event（6-5、11の4-4、M-08）：管理者。募集の通報の ID を受け取り、その募集を非表示にする。
-- 理由の分類が必須（補足は任意）。開催開始前で中止していなければ同時に中止する。戻せない。
-- 措置（hide_event）を記録し、募集を更新する前に private.notify_event(募集, 'hidden', 措置の ID) で通知する
-- （主催者と承認待ち・承認済みの人。終了・中止していた募集は主催者だけ。中止の通知は重ねない）。
-- ない通報は report_not_found、募集の通報でなければ invalid_argument、すでに非表示なら invalid_status
-- ロック：events（FOR NO KEY UPDATE）。同時の非表示は、後の方がロックの後に非表示を見て断る（通知は1回）
-- ---------------------------------------------------------------------
create function private.admin_hide_event(p_report_id uuid, p_reason_code text, p_reason_note text)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_event_id uuid;
  v_event public.events;
  v_action bigint;
  v_now timestamptz;
begin
  if not private.is_report_reason(p_reason_code) or not private.is_valid_note(p_reason_note) then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select r.event_id into v_event_id from private.reports as r where r.id = p_report_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'report_not_found';
  end if;
  if v_event_id is null then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  select * into strict v_event from public.events as e where e.id = v_event_id for no key update;
  if v_event.hidden_at is not null then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;

  insert into private.moderation_actions (admin_id, target_user_id, action, reason_code, reason_note, event_id, report_id)
  values (v_admin, v_event.host_id, 'hide_event', p_reason_code, p_reason_note, v_event.id, p_report_id)
  returning id into v_action;

  perform private.notify_event(v_event.id, 'hidden', v_action);

  v_now := clock_timestamp();
  update public.events
  set hidden_at = v_now,
    status = case when status = 'open' and v_now < starts_at then 'cancelled' else status end,
    cancelled_at = case when status = 'open' and v_now < starts_at then v_now else cancelled_at end
  where id = v_event.id;
end;
$$;

revoke all on function private.admin_hide_event(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function private.admin_hide_event(uuid, text, text) to authenticated;

create function public.admin_hide_event(p_report_id uuid, p_reason_code text, p_reason_note text default null)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.admin_hide_event(p_report_id, p_reason_code, p_reason_note);
$$;

revoke all on function public.admin_hide_event(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.admin_hide_event(uuid, text, text) to authenticated;
