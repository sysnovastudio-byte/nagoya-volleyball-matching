-- =====================================================================
-- 点検用の問い合わせ（docs/06 の12章、docs/13 の3-5）
--
-- 週1回、障害・復元・無料プランの一時停止からの再開の後に、運営者が postgres で実行する
-- （Supabase の SQL Editor に貼る。読むだけで、何も変えない）。
-- 行が返らなければ問題なし。返った行は check（点検の名前）と target（対象の ID など）で調べる。
-- 個人情報（メールアドレス・本文など）は返さない。
-- 試験：supabase/tests/checks/inspection.mjs（問題のない DB で0行、わざと作った問題をすべて見つける）
-- =====================================================================
with
-- 匿名・ログイン済みのロールが実行してよい関数（docs/06 の6-1。これ以外は authenticated・service_role だけ、または実行させない）
anon_allowed(fn) as (values
  ('public.list_events'), ('public.get_event'),
  ('private.list_events'), ('private.get_event'), ('private.can_view_event_photo')
),
fns as (
  select p.oid, n.nspname || '.' || p.proname as fn, p.prosecdef, p.proconfig, p.proacl, p.proowner
  from pg_proc as p join pg_namespace as n on n.oid = p.pronamespace
  where n.nspname in ('public', 'private')
),
-- 最後の停止・解除の措置（docs/06 の4-12）
last_action as (
  select distinct on (target_user_id) target_user_id, action
  from private.moderation_actions
  where action in ('suspend', 'unsuspend')
  order by target_user_id, id desc
)

-- 1. 退会の手続き中のまま1時間以上たった利用者（run-maintenance が再開する。残れば原因を調べる）
select 'withdrawing_stalled' as check, u.id::text as target
from public.users as u
where u.status = 'withdrawing' and u.withdrawal_requested_at < now() - interval '1 hour'

-- 2. 認証アカウントと users の食い違い
union all
select 'user_without_auth', u.id::text
from public.users as u
where u.status in ('active', 'suspended') and not exists (select 1 from auth.users as a where a.id = u.id)
union all
select 'auth_without_user', a.id::text
from auth.users as a
where not exists (select 1 from public.users as u where u.id = a.id)

-- 3. 退会の手続き中・退会した人に残る個人情報（プロフィール・生年月日・主催した募集の住所・写真の記録とファイル）
union all
select 'withdrawn_has_profile', u.id::text
from public.users as u join public.profiles as p on p.user_id = u.id
where u.status in ('withdrawing', 'withdrawn')
union all
select 'withdrawn_has_birthdate', u.id::text
from public.users as u join private.user_birthdates as b on b.user_id = u.id
where u.status in ('withdrawing', 'withdrawn')
union all
select 'withdrawn_has_location', l.event_id::text
from public.event_locations as l
join public.events as e on e.id = l.event_id
join public.users as u on u.id = e.host_id
where u.status in ('withdrawing', 'withdrawn')
union all
select 'withdrawn_has_photo', p.id::text
from public.event_photos as p join public.users as u on u.id = p.host_id
where u.status in ('withdrawing', 'withdrawn')
union all
select 'withdrawn_has_photo_file', o.name
from storage.objects as o
join public.events as e on e.id::text = split_part(o.name, '/', 1)
join public.users as u on u.id = e.host_id
where o.bucket_id = 'event-photos' and u.status = 'withdrawn'

-- 4. 会話の当事者でない送信者のメッセージ、措置と通報の対象者の食い違い
union all
select 'message_sender_not_party', m.id::text
from public.messages as m join public.conversations as c on c.id = m.conversation_id
where m.sender_id not in (c.host_id, c.inquirer_id)
union all
select 'action_report_mismatch', a.id::text
from private.moderation_actions as a join private.reports as r on r.id = a.report_id
where a.target_user_id <> r.subject_user_id

-- 5. 承認済みの人数が定員を超えた募集
union all
select 'over_capacity', e.id::text
from public.events as e
where e.capacity < (
  select count(*) from public.event_participants as ep where ep.event_id = e.id and ep.status = 'approved'
)

-- 6. users.status と最後の措置の食い違い（停止の後に解除されずに利用中、措置なしで停止中）
union all
select 'status_action_mismatch', u.id::text
from public.users as u left join last_action as la on la.target_user_id = u.id
where (u.status = 'active' and la.action = 'suspend')
   or (u.status = 'suspended' and la.action is distinct from 'suspend')

-- 7. 保存期間（docs/06 の5-15）を過ぎて残っているもの（run-maintenance が消す。残れば原因を調べる）
union all
select 'expired_notification', n.id::text
from public.notifications as n
where n.created_at < now() - interval '90 days'
union all
select 'expired_report_note', r.id::text
from private.reports as r
where r.redacted_at is null and r.handled_at < now() - interval '1 year'
union all
select 'expired_hidden_photo', p.id::text
from public.event_photos as p join public.events as e on e.id = p.event_id
where e.hidden_at < now() - interval '1 year'
union all
select 'expired_unverified_user', a.id::text
from auth.users as a
where a.email_confirmed_at is null and a.created_at < now() - interval '30 days'

-- 8. 写真の記録とファイルの食い違い（MVP にプロフィール画像はないため、募集の写真で見る。docs/06 の14-8）
union all
select 'photo_file_missing', p.id::text
from public.event_photos as p
where not exists (select 1 from storage.objects as o where o.bucket_id = 'event-photos' and o.name = p.storage_path)
   or not exists (select 1 from storage.objects as o where o.bucket_id = 'event-photos' and o.name = p.thumbnail_path)
union all
select 'orphan_photo_file', o.name
from storage.objects as o
where o.bucket_id = 'event-photos' and o.created_at < now() - interval '1 hour'
  and not exists (select 1 from public.event_photos as p where o.name in (p.storage_path, p.thumbnail_path))

-- 9. 権限・RLS（docs/06 の6-1・6-2）
union all
select 'rls_disabled', n.nspname || '.' || c.relname
from pg_class as c join pg_namespace as n on n.oid = c.relnamespace
where n.nspname in ('public', 'private') and c.relkind in ('r', 'p') and not c.relrowsecurity
union all
-- 未ログインは表に触れない。private の表と service_role はどの表にも触れない。ログイン済みは読むだけ
select 'table_privilege', g.table_schema || '.' || g.table_name || ' ' || g.grantee || ' ' || g.privilege_type
from information_schema.role_table_grants as g
where g.table_schema in ('public', 'private')
  and (g.grantee in ('PUBLIC', 'anon', 'service_role')
    or (g.grantee = 'authenticated' and (g.table_schema = 'private' or g.privilege_type <> 'SELECT')))
union all
select 'column_privilege', c.table_schema || '.' || c.table_name || '.' || c.column_name || ' ' || c.grantee || ' ' || c.privilege_type
from information_schema.column_privileges as c
where c.table_schema in ('public', 'private')
  and (c.grantee in ('PUBLIC', 'anon', 'service_role')
    or (c.grantee = 'authenticated' and (c.table_schema = 'private' or c.privilege_type <> 'SELECT')))
union all
-- PUBLIC が実行できる関数（作るたびに取り消す）
select 'function_public_execute', f.fn
from fns as f
where exists (
  select 1 from aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) as a
  where a.grantee = 0 and a.privilege_type = 'EXECUTE'
)
union all
select 'function_anon_execute', f.fn
from fns as f
where has_function_privilege('anon', f.oid, 'EXECUTE') and f.fn not in (select fn from anon_allowed)
union all
-- 運営者の SQL だけで使う関数（docs/13 の PR 9）
select 'function_operator_only', f.fn
from fns as f
where f.fn = 'private.start_withdrawal_by_operator'
  and (has_function_privilege('authenticated', f.oid, 'EXECUTE') or has_function_privilege('service_role', f.oid, 'EXECUTE'))
union all
-- SECURITY DEFINER は search_path を空に固定する（docs/06 の6-2）
select 'definer_search_path', f.fn
from fns as f
where f.prosecdef and not coalesce('search_path=""' = any (f.proconfig), false)
  -- 「新しい表に RLS を自動でかける」の設定が作る関数（Supabase のもの。02_grants.sql）
  and f.fn <> 'public.rls_auto_enable'
union all
-- postgres が後から作るものに、API のロールの権限が自動で付かない（02_grants.sql の既定の権限）。
-- 全体の既定の行がないときは、関数を PUBLIC が実行できる（PostgreSQL の初期値）
select 'default_privilege', '* f PUBLIC'
where not exists (
  select 1 from pg_default_acl as d
  where d.defaclrole = 'postgres'::regrole and d.defaclnamespace = 0 and d.defaclobjtype = 'f'
)
union all
select 'default_privilege', d.defaclnamespace::regnamespace::text || ' ' || d.defaclobjtype::text || ' ' || coalesce(r.rolname, 'PUBLIC')
from pg_default_acl as d
cross join lateral aclexplode(d.defaclacl) as a
left join pg_roles as r on r.oid = a.grantee
where d.defaclrole = 'postgres'::regrole
  and d.defaclnamespace in (0, 'public'::regnamespace, 'private'::regnamespace)
  and (a.grantee = 0 or r.rolname in ('anon', 'authenticated', 'service_role'))
union all
select 'private_schema_create', r.rolname
from pg_roles as r
where r.rolname in ('anon', 'authenticated', 'service_role') and has_schema_privilege(r.rolname, 'private', 'CREATE')

order by 1, 2;
