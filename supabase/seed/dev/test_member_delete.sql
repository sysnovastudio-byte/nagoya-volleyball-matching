-- =====================================================================
-- test_member_insert.sql で作った試験用の参加者を消す（開発用プロジェクト volleiko-dev だけ）
--
-- - 試験用の参加者（5eed0000-…-000000000002）の応募と、その応募・本人あての通知も消す
-- - 会話・メッセージ・ブロック・通報・自分が主催した募集などがあると、外部キーで失敗し、何も消さずに終わる
--   （1つのトランザクション）。その場合は、先にそれらを確かめてから消す
-- =====================================================================

begin;

delete from public.notifications
where user_id = '5eed0000-0000-4000-8000-000000000002'
  or participant_id in (
    select ep.id from public.event_participants as ep
    where ep.user_id = '5eed0000-0000-4000-8000-000000000002'
  );
delete from public.event_participants where user_id = '5eed0000-0000-4000-8000-000000000002';
delete from public.profiles where user_id = '5eed0000-0000-4000-8000-000000000002';
delete from private.user_agreements where user_id = '5eed0000-0000-4000-8000-000000000002';
delete from private.user_birthdates where user_id = '5eed0000-0000-4000-8000-000000000002';
delete from public.users where id = '5eed0000-0000-4000-8000-000000000002';
delete from auth.identities where user_id = '5eed0000-0000-4000-8000-000000000002';
delete from auth.users where id = '5eed0000-0000-4000-8000-000000000002';

-- 残ったか（0 のはず）
select count(*) as remaining_test_member from public.users where id = '5eed0000-0000-4000-8000-000000000002';

commit;
