-- 空白のみの判定（private.has_visible_text）の試験（docs/06 の4章の冒頭、PR 2）
-- 見えない文字の一覧は画面（frontend/src/lib/text.ts の INVISIBLE_CHARS）と同じ
begin;

create extension if not exists pgtap with schema extensions;

select no_plan();

-- 一覧の文字は、どれも1文字だけなら「見える文字なし」
select is(
  (select array_agg(c order by c) from (
    select c from generate_series(1, 32) as c
    union all select c from generate_series(127, 160) as c
    union all select unnest(array[5760, 6158])
    union all select c from generate_series(8192, 8207) as c
    union all select c from generate_series(8232, 8239) as c
    union all select c from generate_series(8287, 8303) as c
    union all select unnest(array[12288, 65279])
  ) as l (c) where private.has_visible_text(chr(c))),
  null,
  '一覧の文字（制御文字・空白・ゼロ幅・表示方向）だけの値は、見える文字なしと判定する'
);

-- 一覧の境目のすぐ外の文字は見える
select is(
  (select array_agg(c order by c) from unnest(array[
    33, 126, 161, 5759, 5761, 6157, 6159, 8191, 8208, 8231, 8240, 8286, 8304, 12287, 12289, 65278, 65280
  ]) as l (c) where not private.has_visible_text(chr(c))),
  null,
  '一覧の境目のすぐ外の文字は、見える文字として扱う'
);

select ok(private.has_visible_text(chr(12288) || 'バレー' || chr(8203)), '見える文字が1つでもあれば true');
select ok(not private.has_visible_text(''), '空文字は false');
select is(private.has_visible_text(null), null, 'null は null（必須は NOT NULL で守る）');
select is(private.remove_invisible_chars(' 運' || chr(8203) || '営' || chr(12288) || chr(8238) || ' '), '運営',
  '見えない文字をすべて除く');

-- 「空白のみ不可」の列に CHECK がある
select results_eq(
  $$select conrelid::regclass::text collate "default", conname::text collate "default" from pg_constraint
    where conname like '%\_visible\_check' order by 1$$,
  $$values ('event_locations'::text, 'event_locations_address_visible_check'::text),
           ('events', 'events_title_visible_check'),
           ('messages', 'messages_body_visible_check'),
           ('profiles', 'profiles_nickname_visible_check')$$,
  'ニックネーム・タイトル・住所・メッセージに、見える文字の CHECK がある'
);

-- 今の時刻（private.clock_now。docs/13 の3-4、PR 10）
select ok(private.clock_now() >= now(), '固定しなければ、実際の時刻（clock_timestamp）を返す');
select set_config('test.now', '2030-01-02 03:04:05+09', true);
select is(private.clock_now(), '2030-01-02 03:04:05+09'::timestamptz, '試験では test.now の時刻に固定できる');
set local role authenticated;
select throws_ok($$select private.clock_now()$$, '42501', null, '利用者のロールは実行できない');
reset role;
select set_config('test.now', '', true);
select ok(private.clock_now() >= now(), '空にすると実際の時刻に戻る');

select * from finish();

rollback;
