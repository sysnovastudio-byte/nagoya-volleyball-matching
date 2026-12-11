-- =====================================================================
-- test_admin_insert.sql で作った試験用の管理用アカウントを消す（開発用プロジェクト volleiko-dev だけ）
--
-- - 管理用アカウント（5eed0000-…-000000000003）と、その認証アプリの登録（auth.mfa_factors。auth.users と一緒に消える）を消す
-- - 管理の操作の記録（措置 private.moderation_actions・通報の対応 private.reports.handled_by）が残っていると、
--   外部キーで失敗し、何も消さずに終わる（1つのトランザクション）。記録は消さない。その場合は消さずに、
--   権限を外す（test_admin_insert.sql の最後）だけにする
-- =====================================================================

begin;

delete from private.user_agreements where user_id = '5eed0000-0000-4000-8000-000000000003';
delete from private.user_birthdates where user_id = '5eed0000-0000-4000-8000-000000000003';
delete from public.users where id = '5eed0000-0000-4000-8000-000000000003';
delete from auth.identities where user_id = '5eed0000-0000-4000-8000-000000000003';
delete from auth.users where id = '5eed0000-0000-4000-8000-000000000003';

-- 残ったか（0 のはず）
select count(*) as remaining_test_admin from public.users where id = '5eed0000-0000-4000-8000-000000000003';

commit;
