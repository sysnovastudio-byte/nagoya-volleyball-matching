-- =====================================================================
-- 80_withdrawal.sql：退会・保守の関数（docs/13 の PR 9、docs/06 の5-8・5-15・14-5〜14-7、docs/11 の3-4・4-8）
--
-- - どれも**サーバー専用**。利用者（anon・authenticated）は呼べない。
--   退会は Edge Function（supabase/functions/withdraw-account）が、検証済みの JWT から本人を求め、
--   パスワードの再入力を確かめてから（DB-26）service_role で呼ぶ。対象の ID を利用者から受け取らない（06の6-2）
-- - 保守（途中で止まった退会の再開、期限後の削除、記録のない写真のファイルの削除）は、
--   運営者が scripts/maintenance.mjs（シークレットキーを使う）で動かす（DB-25、14-6）
-- - start_withdrawal_by_operator は private だけに置き、どのロールにも実行を許さない。運営者が DB の管理操作（SQL）で使う（14-7、M-06）
--
-- 退会の段階（5-8・14-5。MVP では再登録の防止（段階3）を作らない）：
--   1. request_withdrawal（start_withdrawal_by_operator）：参加の取り消し、個人情報の削除、withdrawing にする
--   2. 写真のファイルを消す（Edge Function・保守のスクリプトが Storage の API で。list_orphan_photo_files で求める）
--   4・5. finalize_withdrawal：ファイルが残っていないことを確かめ、認証アカウント（auth.users）を消し、withdrawn にする。
--      認証アカウントの削除と状態の変更を1つのトランザクションで行うため、4 と 5 の間で止まることはない
-- 止まった退会（withdrawing のまま）は list_stalled_withdrawals で見つけ、段階2から続ける（DB-25）
-- =====================================================================


-- ---------------------------------------------------------------------
-- 段階1の本体（5-8 の段階1、14-5）。p_by_operator が true のときだけ、利用停止中の人も受け付ける（M-06）。
-- 1. users（対象）を FOR NO KEY UPDATE でロックする。応募・承認・送信などの通常の書き込み（FOR SHARE）の完了を待つ（5-0）
-- 2. 管理者・ない人は not_allowed。すでに withdrawing・withdrawn なら何もしない（再実行は成功とみなす）
-- 3. 主催する開催開始前の募集（中止・非表示を除く）があれば hosting_upcoming_events
--    （停止中の人の募集は停止のときにすべて中止されている。M-03）
-- 4. 開催開始前の承認済みはキャンセル（主催者へ通知）、承認待ちは取り下げ（5-8 の段階1の3）
-- 5. プロフィール・本人の通知・本人が設定したブロック・主催した募集の住所と写真の記録・生年月日を消す（5-8 の段階1の4）
-- 6. withdrawing にする。会話・メッセージ・募集・参加・通報・措置・同意の記録は残す（5-8 の「残すもの」）
-- ---------------------------------------------------------------------
create function private.withdraw_user(p_user_id uuid, p_by_operator boolean)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_user public.users;
  v_now timestamptz;
begin
  select * into v_user from public.users as u where u.id = p_user_id for no key update;
  if not found or v_user.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if v_user.status in ('withdrawing', 'withdrawn') then
    return;
  end if;
  if v_user.status = 'suspended' and not p_by_operator then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;

  if exists (
    select 1 from public.events as e
    where e.host_id = p_user_id and e.status = 'open' and e.hidden_at is null and private.clock_now() < e.starts_at
  ) then
    raise exception using errcode = 'P0001', message = 'hosting_upcoming_events';
  end if;

  -- 参加・応募している開催前の募集を ID 順にロックする（5-0）
  perform 1 from public.events as e
  where e.status = 'open' and e.hidden_at is null and private.clock_now() < e.starts_at
    and exists (
      select 1 from public.event_participants as ep
      where ep.event_id = e.id and ep.user_id = p_user_id and ep.status in ('pending', 'approved')
    )
  order by e.id
  for no key update;

  v_now := private.clock_now();
  perform private.cancel_upcoming_participations(p_user_id, v_now);

  delete from public.profiles where user_id = p_user_id;
  delete from public.notifications where user_id = p_user_id;
  delete from public.blocks where blocker_id = p_user_id;
  delete from public.event_locations as l
    using public.events as e
    where e.id = l.event_id and e.host_id = p_user_id;
  delete from public.event_photos where host_id = p_user_id;
  delete from private.user_birthdates where user_id = p_user_id;

  update public.users set status = 'withdrawing', withdrawal_requested_at = v_now where id = p_user_id;
end;
$$;

revoke all on function private.withdraw_user(uuid, boolean) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- request_withdrawal（6-5、14-7）：**サーバー専用**（service_role）。退会の Edge Function が、
-- 検証済みの JWT から求めた本人の ID と、パスワードの再入力を確かめた後に呼ぶ（DB-26）。
-- 利用中（active）の一般ユーザーだけ。停止中の人は not_allowed（問い合わせで運営者が受け付ける。M-06）
-- ---------------------------------------------------------------------
create function private.request_withdrawal(p_user_id uuid)
  returns void
  language sql
  volatile
  security definer
  set search_path = ''
as $$
  select private.withdraw_user(p_user_id, false);
$$;

revoke all on function private.request_withdrawal(uuid) from public, anon, authenticated, service_role;
grant execute on function private.request_withdrawal(uuid) to service_role;

create function public.request_withdrawal(p_user_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.request_withdrawal(p_user_id);
$$;

revoke all on function public.request_withdrawal(uuid) from public, anon, authenticated, service_role;
grant execute on function public.request_withdrawal(uuid) to service_role;


-- ---------------------------------------------------------------------
-- get_withdrawal_check（docs/13 の8-1 の #1【2026-12-04 ユーザーの決定】。名前は案）：本人。退会の画面を開いたときの確認。
-- 表示のためのもので、退会の時に request_withdrawal がもう一度確かめる。withdraw_user と同じ条件で数える。
-- - 管理者は unavailable（admin）、利用停止中は unavailable（suspended。問い合わせで受け付ける。M-06）
-- - 主催する開催開始前の募集（中止・非表示を除く）があれば hosting_upcoming と、その募集（開始の順）
-- - それ以外は available と、取り消す開催前の参加（承認済み）・応募（承認待ち）の件数
-- 未ログインは auth_required、退会の手続き中・退会済みは not_allowed。同意の版は求めない（退会はできる。DB-18）
-- ---------------------------------------------------------------------
create function private.get_withdrawal_check()
  returns jsonb
  language plpgsql
  stable
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_user public.users;
  v_now timestamptz := private.clock_now();
  v_events jsonb;
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  select * into v_user from public.users as u where u.id = v_uid;
  if not found or v_user.status not in ('active', 'suspended') then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if v_user.role <> 'user' then
    return jsonb_build_object('status', 'unavailable', 'reason', 'admin');
  end if;
  if v_user.status = 'suspended' then
    return jsonb_build_object('status', 'unavailable', 'reason', 'suspended');
  end if;

  select jsonb_agg(
    jsonb_build_object('id', e.id, 'title', e.title, 'starts_at', e.starts_at, 'ends_at', e.ends_at)
    order by e.starts_at, e.id
  )
  into v_events
  from public.events as e
  where e.host_id = v_uid and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at;
  if v_events is not null then
    return jsonb_build_object('status', 'hosting_upcoming', 'events', v_events);
  end if;

  return (
    select jsonb_build_object(
      'status', 'available',
      'approved_participations', count(*) filter (where ep.status = 'approved'),
      'pending_applications', count(*) filter (where ep.status = 'pending')
    )
    from public.event_participants as ep
    join public.events as e on e.id = ep.event_id
    where ep.user_id = v_uid and ep.status in ('pending', 'approved')
      and e.status = 'open' and e.hidden_at is null and v_now < e.starts_at
  );
end;
$$;

revoke all on function private.get_withdrawal_check() from public, anon, authenticated, service_role;
grant execute on function private.get_withdrawal_check() to authenticated;

create function public.get_withdrawal_check()
  returns jsonb
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.get_withdrawal_check();
$$;

revoke all on function public.get_withdrawal_check() from public, anon, authenticated, service_role;
grant execute on function public.get_withdrawal_check() to authenticated;


-- ---------------------------------------------------------------------
-- start_withdrawal_by_operator（14-5・14-7、M-06）：運営者だけ。Data API の入口を作らず、どのロールにも実行を許さない。
-- 運営者が本人確認のうえ、DB の管理操作（SQL）で実行する。利用中・利用停止中の一般ユーザーを受け付ける。
-- 以後の段階（写真のファイル・認証アカウント）は、保守のスクリプトが止まった退会として続ける
-- ---------------------------------------------------------------------
create function private.start_withdrawal_by_operator(p_user_id uuid)
  returns void
  language sql
  volatile
  security definer
  set search_path = ''
as $$
  select private.withdraw_user(p_user_id, true);
$$;

revoke all on function private.start_withdrawal_by_operator(uuid) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- list_orphan_photo_files（06の7-1、5-8 の段階2）：**サーバー専用**。記録（event_photos）のない写真のファイルの置き場所。
-- - p_user_id がないとき：置いてから1時間を過ぎたものだけ（Edge Function が置いた後・記録の前のものを消さないため）
-- - p_user_id があるとき：その人（退会の手続き中・退会済み）が主催した募集の置き場所のもの。置いた時刻によらない（退会ですぐ消す）
-- 1回1000件まで。消すのは呼び出し元（Storage の API。SQL からは消せない）
-- ---------------------------------------------------------------------
create function private.list_orphan_photo_files(p_user_id uuid)
  returns setof text
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select o.name
  from storage.objects as o
  where o.bucket_id = 'event-photos'
    and not exists (
      select 1 from public.event_photos as p where o.name in (p.storage_path, p.thumbnail_path)
    )
    and case
      when p_user_id is null then o.created_at < now() - interval '1 hour'
      else exists (
        select 1 from public.events as e
        join public.users as u on u.id = e.host_id
        where e.host_id = p_user_id and u.status in ('withdrawing', 'withdrawn')
          and e.id::text = split_part(o.name, '/', 1)
      )
    end
  order by o.name
  limit 1000;
$$;

revoke all on function private.list_orphan_photo_files(uuid) from public, anon, authenticated, service_role;
grant execute on function private.list_orphan_photo_files(uuid) to service_role;

create function public.list_orphan_photo_files(p_user_id uuid default null)
  returns setof text
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select private.list_orphan_photo_files(p_user_id);
$$;

revoke all on function public.list_orphan_photo_files(uuid) from public, anon, authenticated, service_role;
grant execute on function public.list_orphan_photo_files(uuid) to service_role;


-- ---------------------------------------------------------------------
-- finalize_withdrawal（6-5、5-8 の段階4・5）：**サーバー専用**。
-- 対象を FOR NO KEY UPDATE でロックし、withdrawing であること、主催した募集の写真のファイルが Storage に残っていないこと
-- （photo_files_remain）を確かめてから、認証アカウント（auth.users。セッション・多要素認証などもいっしょに消える）を消し、
-- withdrawn にする。withdrawn なら何もしない。ない・管理者は not_allowed、それ以外の状態は invalid_status
-- ---------------------------------------------------------------------
create function private.finalize_withdrawal(p_user_id uuid)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_user public.users;
begin
  select * into v_user from public.users as u where u.id = p_user_id for no key update;
  if not found or v_user.role <> 'user' then
    raise exception using errcode = 'P0001', message = 'not_allowed';
  end if;
  if v_user.status = 'withdrawn' then
    return;
  end if;
  if v_user.status <> 'withdrawing' then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;
  if exists (
    select 1 from storage.objects as o
    join public.events as e on e.id::text = split_part(o.name, '/', 1)
    where o.bucket_id = 'event-photos' and e.host_id = p_user_id
  ) then
    raise exception using errcode = 'P0001', message = 'photo_files_remain';
  end if;

  delete from auth.users where id = p_user_id;
  update public.users set status = 'withdrawn', withdrawn_at = private.clock_now() where id = p_user_id;
end;
$$;

revoke all on function private.finalize_withdrawal(uuid) from public, anon, authenticated, service_role;
grant execute on function private.finalize_withdrawal(uuid) to service_role;

create function public.finalize_withdrawal(p_user_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.finalize_withdrawal(p_user_id);
$$;

revoke all on function public.finalize_withdrawal(uuid) from public, anon, authenticated, service_role;
grant execute on function public.finalize_withdrawal(uuid) to service_role;


-- ---------------------------------------------------------------------
-- list_stalled_withdrawals（6-5、14-5、DB-25）：**サーバー専用**。withdrawing のままの人（古い順）。
-- 保守のスクリプトが段階2から続ける（Edge Function の処理中のものを含み得るが、どの段階も再実行してよい）
-- ---------------------------------------------------------------------
create function private.list_stalled_withdrawals()
  returns table (user_id uuid, withdrawal_requested_at timestamptz)
  language sql
  stable
  security definer
  set search_path = ''
as $$
  select u.id, u.withdrawal_requested_at
  from public.users as u
  where u.status = 'withdrawing'
  order by u.withdrawal_requested_at, u.id;
$$;

revoke all on function private.list_stalled_withdrawals() from public, anon, authenticated, service_role;
grant execute on function private.list_stalled_withdrawals() to service_role;

create function public.list_stalled_withdrawals()
  returns table (user_id uuid, withdrawal_requested_at timestamptz)
  language sql
  stable
  security invoker
  set search_path = ''
as $$
  select * from private.list_stalled_withdrawals();
$$;

revoke all on function public.list_stalled_withdrawals() from public, anon, authenticated, service_role;
grant execute on function public.list_stalled_withdrawals() to service_role;


-- ---------------------------------------------------------------------
-- purge_expired（5-15、14-6、11の4-8）：**サーバー専用**。期限を過ぎたものを消し、件数を返す。
-- - 通知：作成から90日（本人が削除したかによらない）
-- - 通報：対応が終わってから1年。控え・補足・対応の記録を空にし、redacted_at を設定する（行は残す）
-- - 非表示の募集の写真：非表示から1年。記録を消す（ファイルは記録のないファイルとして保守のスクリプトが消す）
-- - 規約等への同意の記録：退会（withdrawn_at）から1年。行を消す（5-15、docs/13 の8-1 の #2）
-- 削除を止める記録（retention_holds）は MVP にない（14-6、DB-23）
-- ---------------------------------------------------------------------
create function private.purge_expired()
  returns jsonb
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_notifications integer;
  v_reports integer;
  v_photos integer;
  v_agreements integer;
begin
  delete from public.notifications where created_at < now() - interval '90 days';
  get diagnostics v_notifications = row_count;

  update private.reports
  set snapshot = null, detail = null, resolution_note = null, redacted_at = now()
  where redacted_at is null and handled_at < now() - interval '1 year';
  get diagnostics v_reports = row_count;

  delete from public.event_photos as p
    using public.events as e
    where e.id = p.event_id and e.hidden_at < now() - interval '1 year';
  get diagnostics v_photos = row_count;

  delete from private.user_agreements as a
    using public.users as u
    where u.id = a.user_id and u.status = 'withdrawn' and u.withdrawn_at < now() - interval '1 year';
  get diagnostics v_agreements = row_count;

  return jsonb_build_object(
    'notifications', v_notifications, 'reports', v_reports, 'hidden_event_photos', v_photos,
    'agreements', v_agreements
  );
end;
$$;

revoke all on function private.purge_expired() from public, anon, authenticated, service_role;
grant execute on function private.purge_expired() to service_role;

create function public.purge_expired()
  returns jsonb
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.purge_expired();
$$;

revoke all on function public.purge_expired() from public, anon, authenticated, service_role;
grant execute on function public.purge_expired() to service_role;


-- ---------------------------------------------------------------------
-- delete_unverified_users（5-15、14-6、DB-14）：**サーバー専用**。登録から30日を過ぎ、メール認証が済んでいない
-- アカウントを消す。1件ずつ、認証アカウントの行をロックして未認証のままであることを確かめ、
-- 生年月日・同意の記録・users・認証アカウントを1つのトランザクションで消す（認証の確認とは行のロックで前後する）。
-- ほかの表から参照されている人（外部キーで消せない）は消さずに数え、運営者が調べる（5-15 の3）。
-- 未認証の人はログインできないため、募集・写真はない（あれば参照があるとして残る）
-- ---------------------------------------------------------------------
create function private.delete_unverified_users()
  returns jsonb
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_id uuid;
  v_deleted integer := 0;
  v_skipped integer := 0;
begin
  for v_id in
    select au.id from auth.users as au
    join public.users as u on u.id = au.id
    where au.email_confirmed_at is null and au.created_at < now() - interval '30 days'
      and u.role = 'user' and u.status = 'active'
    order by au.id
  loop
    perform 1 from auth.users as au
    where au.id = v_id and au.email_confirmed_at is null and au.created_at < now() - interval '30 days'
    for update;
    if not found then
      continue;
    end if;
    begin
      delete from private.user_birthdates where user_id = v_id;
      delete from private.user_agreements where user_id = v_id;
      delete from public.users where id = v_id;
      delete from auth.users where id = v_id;
      v_deleted := v_deleted + 1;
    exception
      when foreign_key_violation then
        v_skipped := v_skipped + 1;
    end;
  end loop;
  return jsonb_build_object('deleted', v_deleted, 'skipped', v_skipped);
end;
$$;

revoke all on function private.delete_unverified_users() from public, anon, authenticated, service_role;
grant execute on function private.delete_unverified_users() to service_role;

create function public.delete_unverified_users()
  returns jsonb
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.delete_unverified_users();
$$;

revoke all on function public.delete_unverified_users() from public, anon, authenticated, service_role;
grant execute on function public.delete_unverified_users() to service_role;
