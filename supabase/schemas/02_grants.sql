-- =====================================================================
-- 02_grants.sql：権限（docs/06 の6-1、docs/13 の2-3）
--
-- 今は取り消し（REVOKE）だけを書く【2026-12-01 ユーザーの決定】。
-- 開発用・本番用のプロジェクトでは「新しい表に API の権限を自動で与える」をオフにしているが、
-- その設定に頼らず、14の表と private スキーマから、PUBLIC・anon・authenticated・service_role の
-- 権限を明示的に取り消す。
-- 与える権限（GRANT）は、その表を使う各PR（docs/13 の2-2）で、RLS のポリシー・試験と一緒に加える。
-- private スキーマには、USAGE と、06の6-1 の表の処理本体・判定関数の EXECUTE だけを与え、
-- 表の権限は与えない。private は Data API に出さない（docs/13 の2-4 の B）【2026-12-01 ユーザーの決定】。
-- 関数の EXECUTE は、関数を定める 03 以降のファイルに、関数のすぐ後に書く
-- （このファイルは関数より先に読まれるため）。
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

-- 既定の権限（06の6-1「既定の権限そのものも変更し」、PR 10）【2026-12-04 ユーザーの決定】。
-- 移行を当てる postgres が後から作る表・連番・関数に、API のロールの権限が自動で付かないようにする。
-- 与える権限は、これまでどおり各ファイルで明示する。
-- スキーマごとの既定の権限は、全体の既定に足すことしかできないため、関数の PUBLIC の実行は全体の既定から取り消す。
-- supabase_admin が作るもの（Supabase の部品）は対象外（postgres からは変えられない）
alter default privileges for role postgres in schema public
  revoke all on tables from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  revoke all on sequences from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  revoke all on functions from anon, authenticated, service_role;
alter default privileges for role postgres in schema private
  revoke all on tables from anon, authenticated, service_role;
alter default privileges for role postgres in schema private
  revoke all on sequences from anon, authenticated, service_role;
alter default privileges for role postgres in schema private
  revoke all on functions from anon, authenticated, service_role;
alter default privileges for role postgres
  revoke execute on functions from public;


-- ---------------------------------------------------------------------
-- 与える権限（PR 2：feat/AUTH-01-users-profiles）
-- ---------------------------------------------------------------------

-- private の USAGE（06の6-1。docs/13 の2-4 の B）。表の権限は与えないため、
-- USAGE があっても private の表は読めない。関数は EXECUTE を与えたものだけ呼べる
grant usage on schema private to anon, authenticated, service_role;

-- users：自分の行だけ（RLS。06の6-4）
grant select on table public.users to authenticated;

-- profiles：自分の行だけ（RLS。06の6-4）。他人の分は get_profiles で返す
grant select on table public.profiles to authenticated;


-- ---------------------------------------------------------------------
-- 与える権限（PR 3：feat/EVT-01-events）
-- ---------------------------------------------------------------------

-- events：見られる募集だけ（RLS。06の6-4）。client_request_id を除く列だけ（06の6-1。MVP に revision はない）。
-- 未ログインには与えない（list_events・get_event を使う）
grant select (
  id, host_id, sport, title, starts_at, ends_at, municipality, ward, target_levels, kind,
  description, belongings, capacity, fee, website_url, status, cancelled_at, hidden_at,
  hidden_by_host_at, created_at, updated_at
) on table public.events to authenticated;

-- event_locations：住所を読めるのは主催者（と、PR 4 で承認された参加者）だけ（RLS。06の5-4）
grant select on table public.event_locations to authenticated;

-- event_photos：表の権限は与えない。置き場所は get_event・list_events が返す


-- ---------------------------------------------------------------------
-- 与える権限（PR 4：feat/APP-01-applications）
-- ---------------------------------------------------------------------

-- event_participants：自分の申請と、自分が主催する非表示でない募集への申請だけ（RLS。06の6-4）。
-- 取り消しの理由（revoke_reason）は参加者に見せないため、本人が一覧から削除したか（hidden_by_user_at）は
-- 主催者に見せないため、どちらも与えない。未ログインには与えない
grant select (
  id, event_id, host_id, user_id, attempt_no, status, applied_at, decided_at, cancelled_at,
  revoked_at, retracted_at, updated_at
) on table public.event_participants to authenticated;


-- ---------------------------------------------------------------------
-- 与える権限（PR 5：feat/MSG-01-conversations）
-- ---------------------------------------------------------------------

-- conversations：自分が当事者の会話だけ（RLS。06の6-4）。既読の位置（*_last_read_seq）は相手の既読を
-- 見せないため与えない（14-4。自分の「未読あり」は get_my_conversations が返す）。未ログインには与えない
grant select (
  id, event_id, host_id, inquirer_id, started_by, created_at, last_message_at
) on table public.conversations to authenticated;

-- messages：自分が当事者の会話のメッセージだけ（RLS。06の5-7）。client_request_id を除く列（06の6-1）。
-- 追加は send_message だけ（直接の INSERT の権限を与えない）
grant select (
  id, seq, conversation_id, sender_id, body, created_at
) on table public.messages to authenticated;


-- ---------------------------------------------------------------------
-- 与える権限（PR 6：feat/SAFE-04-blocks）
-- ---------------------------------------------------------------------

-- blocks：本人のブロックだけ（RLS。06の6-4）。相手のプロフィールで「ブロック中」と解除を示すため。
-- 追加・解除は block_user・unblock_user だけ（直接の書き込みの権限を与えない）。未ログインには与えない
grant select on table public.blocks to authenticated;


-- ---------------------------------------------------------------------
-- 与える権限（PR 7：feat/NTF-01-notifications）
-- ---------------------------------------------------------------------

-- notifications：本人の通知だけ（RLS。06の6-4）。重複防止の鍵（dedupe_key）を除く列（06の6-1）。
-- 作成は各業務処理、既読・削除は関数だけ（直接の書き込みの権限を与えない）。未ログインには与えない
grant select (
  id, user_id, type, event_id, participant_id, read_at, deleted_at, created_at
) on table public.notifications to authenticated;
