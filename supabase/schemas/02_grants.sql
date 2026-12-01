-- =====================================================================
-- 02_grants.sql：権限（docs/06 の6-1、docs/13 の2-3）
--
-- 今は取り消し（REVOKE）だけを書く【2026-12-01 ユーザーの決定】。
-- 開発用・本番用のプロジェクトでは「新しい表に API の権限を自動で与える」をオフにしているが、
-- その設定に頼らず、14の表と private スキーマから、PUBLIC・anon・authenticated・service_role の
-- 権限を明示的に取り消す。
-- 与える権限（GRANT）は、その表を使う各PR（docs/13 の2-2）で、RLS のポリシー・試験と一緒に加える。
-- private スキーマには、どのPRでも与えない。
-- =====================================================================

-- private スキーマ（Data API に出さない。06の6-1）
revoke all on schema private from public, anon, authenticated, service_role;

-- public の表（10個）
revoke all on table
  public.users,
  public.profiles,
  public.events,
  public.event_locations,
  public.event_photos,
  public.event_participants,
  public.conversations,
  public.messages,
  public.blocks,
  public.notifications
from public, anon, authenticated, service_role;

-- private の表（4個）
revoke all on table
  private.user_birthdates,
  private.user_agreements,
  private.reports,
  private.moderation_actions
from public, anon, authenticated, service_role;

-- 連番（identity）の順序
revoke all on sequence
  public.messages_seq_seq,
  private.user_agreements_id_seq,
  private.moderation_actions_id_seq
from public, anon, authenticated, service_role;

-- 「新しい表に RLS を自動でかける」の設定が作る関数 public.rls_auto_enable()（event trigger 用、
-- SECURITY DEFINER）は、既定で PUBLIC が実行できる。Supabase のセキュリティの指摘を受け、
-- public・anon・authenticated から実行の権限を取り消す【2026-12-01 ユーザーの決定】。
-- event trigger の動作には実行の権限が要らないため、新しい表に RLS がかかることは変わらない。
-- この関数は設定が作るもので、ローカルや GitHub Actions の DB には無いため、あるときだけ取り消す
do $$
begin
  if to_regprocedure('public.rls_auto_enable()') is not null then
    revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
  end if;
end
$$;
