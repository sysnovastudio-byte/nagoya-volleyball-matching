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
