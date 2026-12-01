-- supabase/schemas/02_grants.sql の末尾（rls_auto_enable の実行の権限の取り消し）を写したもの。
-- 2回目からの移行を作る GitHub Actions のワークフローがまだないため、追記した部分だけを写した（docs/13 の2-3）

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
