-- =====================================================================
-- 50_blocks.sql：ブロック（blocks）の関数・ポリシー
-- （docs/13 の PR 6、docs/06 の4-9・5-0・5-3・6-4・6-5、docs/11 の3-1）
--
-- - 入口は public（SECURITY INVOKER）、処理本体は private（SECURITY DEFINER）。docs/13 の2-4 の B
-- - 決定済みのルール：ブロック中はお互いに送信・新しい会話・申請ができない（判定は
--   private.is_counterpart_available、03_common.sql）／すでにある申請・参加と会話は残る／
--   相手に知らせない（本人のブロックしか読めず、拒否のコードは相手の停止・退会と同じ）／
--   解除は相手のプロフィールから／回数の上限なし（M-13）／一覧の画面なし（M-12）
-- - 未登録（profiles なし）でもブロックできる（SD-14。require_user_read だけ）
-- - ロックの順（5-0）：users（両者、ID の小さい順、FOR NO KEY UPDATE）。送信・申請・会話の開始は
--   両者を FOR SHARE で取るため、ブロックの確定を待ち、その後の判定は必ず拒否される（5-3）
-- - 同じ操作の繰り返しは何もしない（相手が先にブロックしていても、それを知らせない）
-- =====================================================================


-- 本人のブロックだけを読める（相手は自分がブロックされているか分からない）。利用中（active）だけ
create policy blocks_select_own
  on public.blocks
  for select
  to authenticated
  using (
    (select private.is_active_user())
    and blocker_id = (select auth.uid())
  );


-- ---------------------------------------------------------------------
-- block_user / unblock_user（06の6-5）：本人。相手は引数の ID
-- 自分自身・null は invalid_argument、ない利用者は user_not_found
-- ---------------------------------------------------------------------
create function private.set_block(p_user_id uuid, p_block boolean)
  returns void
  language plpgsql
  volatile
  security definer
  set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'auth_required';
  end if;
  if p_user_id is null or p_user_id = v_uid then
    raise exception using errcode = 'P0001', message = 'invalid_argument';
  end if;

  perform 1 from public.users as u
  where u.id in (v_uid, p_user_id)
  order by u.id
  for no key update;
  perform private.require_user_read();

  if not exists (select 1 from public.users as u where u.id = p_user_id) then
    raise exception using errcode = 'P0001', message = 'user_not_found';
  end if;

  if p_block then
    insert into public.blocks (blocker_id, blocked_id)
    values (v_uid, p_user_id)
    on conflict on constraint blocks_pkey do nothing;
  else
    delete from public.blocks as b
    where b.blocker_id = v_uid and b.blocked_id = p_user_id;
  end if;
end;
$$;

revoke all on function private.set_block(uuid, boolean) from public, anon, authenticated, service_role;
grant execute on function private.set_block(uuid, boolean) to authenticated;

create function public.block_user(p_user_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.set_block(p_user_id, true);
$$;

revoke all on function public.block_user(uuid) from public, anon, authenticated, service_role;
grant execute on function public.block_user(uuid) to authenticated;

create function public.unblock_user(p_user_id uuid)
  returns void
  language sql
  volatile
  security invoker
  set search_path = ''
as $$
  select private.set_block(p_user_id, false);
$$;

revoke all on function public.unblock_user(uuid) from public, anon, authenticated, service_role;
grant execute on function public.unblock_user(uuid) to authenticated;
