-- =====================================================================
-- test_events_insert.sql で入れた試験用の募集と主催者を消す（開発用プロジェクト volleiko-dev だけ）
--
-- - 消すのは、試験用の主催者（5eed0000-…-000000000001）と、その募集・住所だけ
-- - 試験用の募集に応募・会話・通知・通報などがあると、外部キーで失敗し、何も消さずに終わる
--   （1つのトランザクション）。その場合は、先にそれらを確かめてから消す
-- - 写真は置けない（主催者がログインできない）ため、Storage のファイルは残らない
-- =====================================================================

begin;

delete from public.event_locations
where event_id in (
  select e.id from public.events as e where e.host_id = '5eed0000-0000-4000-8000-000000000001'
);
delete from public.events where host_id = '5eed0000-0000-4000-8000-000000000001';
delete from public.profiles where user_id = '5eed0000-0000-4000-8000-000000000001';
delete from private.user_agreements where user_id = '5eed0000-0000-4000-8000-000000000001';
delete from private.user_birthdates where user_id = '5eed0000-0000-4000-8000-000000000001';
delete from public.users where id = '5eed0000-0000-4000-8000-000000000001';
delete from auth.users where id = '5eed0000-0000-4000-8000-000000000001';

-- 残った件数（0 のはず）
select count(*) as remaining_test_events
from public.events
where host_id = '5eed0000-0000-4000-8000-000000000001';

commit;
