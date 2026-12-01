-- 最初の移行。比べる元が空のため、supabase/schemas/*.sql を番号の順に写したもの（docs/13 の2-3）

-- =====================================================================
-- 01_tables.sql：MVP（限定公開）の表（docs/06 の14-1 の14個。event_photos と user_birthdates を加えた【2026-11-30 ユーザーの決定】）
--
-- 宣言的スキーマ（docs/13 の2-1）。このファイルを正とし、
-- `supabase db schema declarative sync` で supabase/migrations/ に移行を作る。
--
-- ここに書くもの：スキーマ、表、選択式の値（CHECK）、主キー、外部キー、NOT NULL、
--   一意、CHECK 制約、インデックス、RLS の有効化
-- ここに書かないもの：権限（GRANT・REVOKE）、RLS のポリシー、関数、トリガー
--   （02 以降のファイルに、docs/13 の PR ごとに試験と一緒に作る）
--   → それまでは、RLS を有効にしてポリシーがないため、どのロールも行を読めない
--
-- 共通の決まり（docs/06 の4章の冒頭）：
--   - 空白のみの判定：空白（全角を含む）・制御文字・ゼロ幅文字・表示方向を変える文字の
--     ほかに、1文字以上あること。下の「空白のみ不可」の正規表現で判定する
--     03_common.sql を作るときに共通の IMMUTABLE な関数へ置き換え、画面の判定と同じ文字の
--     一覧にそろえる【2026-11-30 ユーザーの決定】
--   - 文字数：char_length（コードポイントの数）で数える。画面も同じ数え方（06の4章）【2026-11-30 ユーザーの決定】
--   - 改行を認めるのは、説明・持ち物・自己紹介・集合場所・メッセージ・補足・対応の記録だけ【2026-11-30 ユーザーの決定】
--   - 外部キーの削除時の動作は既定（NO ACTION）。未認証アカウントの削除（5-15）を作る PR 9 で
--     確かめる【2026-11-30 ユーザーの決定】
--   - 初期値は 06 に定めがあるものだけ置く。ほかは関数が設定する（主キーの gen_random_uuid() を除く）【2026-11-30 ユーザーの決定】
--   - 選択式の値：06の4-19 の値を CHECK にする
--   - created_at・updated_at は DB 側で設定する（updated_at の更新はトリガーで行う。後のPR）
--   - 変更しない列（主キー・created_at・当事者の外部キー・attempt_no・client_request_id・
--     dedupe_key）の変更の拒否は、トリガーで行う（後のPR）
--
-- 【未実行】この環境では Supabase を動かせないため、構文・動作を確かめていない。
-- =====================================================================

-- 置き場所（06の2章）。private は Data API に公開しない（06の6-1、設定は PR 0）
create schema if not exists private;


-- ---------------------------------------------------------------------
-- users（06の4-1、14-1）
-- 権限・利用状態。auth.users と同じ id。auth.users への外部キーは置かない（5-8）
-- MVPでは withdrawn_while_suspended を作らない（14-1）
-- ---------------------------------------------------------------------
create table public.users (
  -- 主キー。auth.users.id と同じ値（4-1）
  id uuid primary key,
  -- user / admin。運営者がDBの管理操作で付与する（4-1、Q-28）
  role text not null default 'user'
    constraint users_role_check check (role in ('user', 'admin')),
  -- active / suspended / withdrawing（退会処理中）/ withdrawn（退会済み）（4-1）
  status text not null default 'active'
    constraint users_status_check
      check (status in ('active', 'suspended', 'withdrawing', 'withdrawn')),
  -- 状態を最後に変えた日時（4-1）
  status_changed_at timestamptz not null default now(),
  -- 退会処理を始めた日時（4-1）
  withdrawal_requested_at timestamptz,
  -- 退会が完了した日時（4-1）
  withdrawn_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  -- withdrawing・withdrawn のときだけ withdrawal_requested_at がある（4-1）
  constraint users_withdrawal_requested_check
    check ((status in ('withdrawing', 'withdrawn')) = (withdrawal_requested_at is not null)),
  -- withdrawn のときだけ withdrawn_at がある（4-1）
  constraint users_withdrawn_at_check
    check ((status = 'withdrawn') = (withdrawn_at is not null)),
  -- 管理者は active に限る（停止・退会できない。先に権限を外す）（4-1）
  constraint users_admin_active_check
    check (role <> 'admin' or status = 'active')
);

-- 退会処理の点検（6-6）
create index users_withdrawing_idx on public.users (status) where status = 'withdrawing';

alter table public.users enable row level security;


-- ---------------------------------------------------------------------
-- user_birthdates（06の4-21、14-1）【2026-11-30 ユーザーの決定】
-- 生年月日。本人と運営者だけが扱う。ほかの利用者・画面・管理画面には出さず、
-- 年代（20代〜60代以上）だけを、表示する関数が日本時間の今日の日付から計算して返す
-- 追加は登録時のトリガーだけ。利用者は変更できない（誤りは問い合わせで運営者が直す。11の7-1）
-- 退会時に行を消す（5-8）。20歳以上かどうかは、現在の日付を使うため CHECK では書けず、登録時のトリガーで確かめる
-- ---------------------------------------------------------------------
create table private.user_birthdates (
  -- 主キー、外部キー → users.id（4-21）
  user_id uuid primary key references public.users (id),
  -- 生年月日（4-21）。下限は 1900-01-01。上限（20歳以上）はトリガーで確かめる
  birthdate date not null
    constraint user_birthdates_birthdate_check check (birthdate >= date '1900-01-01'),
  created_at timestamptz not null default now(),
  -- 運営者が誤りを直したときに変わる（4-21）
  updated_at timestamptz not null default now()
);

alter table private.user_birthdates enable row level security;


-- ---------------------------------------------------------------------
-- user_agreements（06の4-17、14-1）
-- 規約等への同意の記録。追加は登録時のトリガーだけ（M-13、14-1）
-- ---------------------------------------------------------------------
create table private.user_agreements (
  -- 主キー。連番（4-17）
  id bigint generated always as identity primary key,
  user_id uuid not null references public.users (id),
  -- terms / privacy / message_review（4-17）
  document text not null
    constraint user_agreements_document_check
      check (document in ('terms', 'privacy', 'message_review')),
  -- 文書の版。施行日の YYYY-MM-DD（4-17）【2026-11-30 ユーザーの決定】。仮の文章の間は開発用の日付
  version text not null
    constraint user_agreements_version_check check (version ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'),
  agreed_at timestamptz not null default now(),

  constraint user_agreements_unique unique (user_id, document, version)
);

alter table private.user_agreements enable row level security;


-- ---------------------------------------------------------------------
-- profiles（06の4-2、14-1）
-- 行があることを「必須プロフィールの入力済み」とみなす（Q-40）
-- MVPの列は user_id・nickname・experience_level・bio・gender・日時だけ（M-01、14-1）
-- 年代は列に持たない。user_birthdates から表示のたびに計算する【2026-11-30 ユーザーの決定】
-- ---------------------------------------------------------------------
create table public.profiles (
  -- 主キー、外部キー → users.id（4-2）
  user_id uuid primary key references public.users (id),
  -- 空白のみ不可。1〜20文字。重複を認める。改行不可（4-2）
  nickname text not null
    constraint profiles_nickname_check check (
      char_length(nickname) between 1 and 20
      and nickname ~ '[^[:space:][:cntrl:]  ᠎ -‏ -  -⁯　﻿]'
      and nickname !~ '[\r\n]'
    ),
  -- 未経験者・初心者・経験者（4-2、4-19）
  experience_level text not null
    constraint profiles_experience_level_check
      check (experience_level in ('inexperienced', 'beginner', 'experienced')),
  -- 自己紹介。500文字まで。改行可（4-2）
  bio text
    constraint profiles_bio_check check (char_length(bio) <= 500),
  -- 性別。任意（4-2、4-19）
  gender text
    constraint profiles_gender_check
      check (gender in ('male', 'female', 'other', 'no_answer')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.profiles enable row level security;


-- ---------------------------------------------------------------------
-- events（06の4-3、14-1・14-3）
-- 公開してよい情報だけを置く。MVPの status は open / cancelled だけ、revision を作らない（M-02・M-03）
-- ---------------------------------------------------------------------
create table public.events (
  -- 主キー（4-3）
  id uuid primary key default gen_random_uuid(),
  -- 主催者。外部キー → users.id。変更不可（4-3）
  host_id uuid not null references public.users (id),
  -- 競技（4-3、4-19）【2026-11-30 ユーザーの決定】。将来ほかの球技を加えるための列で、今は volleyball だけ。
  -- 画面には出さない。値を加えるときに決めることは 09 の「ほかの球技を加えるときに決めること」
  sport text not null default 'volleyball'
    constraint events_sport_check check (sport in ('volleyball')),
  -- 空白のみ不可。50文字まで。改行不可（4-3）
  title text not null
    constraint events_title_check check (
      char_length(title) <= 50
      and title ~ '[^[:space:][:cntrl:]  ᠎ -‏ -  -⁯　﻿]'
      and title !~ '[\r\n]'
    ),
  -- 開催日時（4-3）。1年以内は関数で検証する（DB-04）
  starts_at timestamptz not null,
  -- 終了日時（4-3）
  ends_at timestamptz not null,
  -- 開催地の市町村。愛知県の54市町村（4-3、4-19）
  municipality text not null
    constraint events_municipality_check check (municipality in (
      'nagoya', 'toyohashi', 'okazaki', 'ichinomiya', 'seto', 'handa', 'kasugai', 'toyokawa',
      'tsushima', 'hekinan', 'kariya', 'toyota', 'anjo', 'nishio', 'gamagori', 'inuyama',
      'tokoname', 'konan', 'komaki', 'inazawa', 'shinshiro', 'tokai', 'obu', 'chita',
      'chiryu', 'owariasahi', 'takahama', 'iwakura', 'toyoake', 'nisshin', 'tahara', 'aisai',
      'kiyosu', 'kitanagoya', 'yatomi', 'miyoshi', 'ama', 'nagakute', 'togo', 'toyoyama',
      'oguchi', 'fuso', 'oharu', 'kanie', 'tobishima', 'agui', 'higashiura', 'minamichita',
      'mihama', 'taketoyo', 'kota', 'shitara', 'toei', 'toyone'
    )),
  -- 区。名古屋市なら16区のいずれかが必須、ほかの市町村では空（4-3、4-19）
  ward text
    constraint events_ward_value_check check (ward in (
      'chikusa', 'higashi', 'kita', 'nishi', 'nakamura', 'naka', 'showa', 'mizuho',
      'atsuta', 'nakagawa', 'minato', 'minami', 'moriyama', 'midori', 'meito', 'tempaku'
    )),
  -- 対象レベル。1つ以上、決めた値だけ、重複不可（4-3、4-19）
  -- 値は3種類のため、重複の禁止を要素の組み合わせで書く。03_common.sql で共通の関数に置き換える【2026-11-30 ユーザーの決定】
  target_levels text[] not null
    constraint events_target_levels_check check (
      cardinality(target_levels) between 1 and 3
      and array_position(target_levels, null) is null
      and target_levels <@ array['inexperienced', 'beginner', 'experienced']::text[]
      and (cardinality(target_levels) < 2 or target_levels[1] <> target_levels[2])
      and (cardinality(target_levels) < 3
        or (target_levels[1] <> target_levels[3] and target_levels[2] <> target_levels[3]))
    ),
  -- 種別。任意（4-3、4-19）
  kind text
    constraint events_kind_check check (kind in ('men', 'women', 'mixed')),
  -- 説明。1,000文字まで。改行可（4-3）
  description text
    constraint events_description_check check (char_length(description) <= 1000),
  -- 持ち物。200文字まで。改行可（4-3）
  belongings text
    constraint events_belongings_check check (char_length(belongings) <= 200),
  -- 募集人数 1〜100（主催者を含まない）。承認済み人数以上に保つのは関数（4-3、5-1）
  capacity integer not null
    constraint events_capacity_check check (capacity between 1 and 100),
  -- 参加費（円）0〜50,000（4-3）
  fee integer not null
    constraint events_fee_check check (fee between 0 and 50000),
  -- サークルのホームページ。任意。https だけ、500文字まで（4-3）【2026-11-30 ユーザーの決定】
  -- 利用者名・パスワードを含むURL（https://名前@…）は行き先を偽れるため、@ を含むホスト部を断る。
  -- ホスト部には「.」が1つ以上要る。画面の判定（frontend の checkWebsiteUrl）と同じ条件
  website_url text
    constraint events_website_url_check check (
      char_length(website_url) <= 500
      and website_url ~ '^https://[^[:space:]/?#@]+\.[^[:space:]/?#@]+([/?#][^[:space:]]*)?$'
    ),
  -- open（受付中）/ cancelled（中止）。MVPに closed はない（4-3、14-1、M-03）
  status text not null default 'open'
    constraint events_status_check check (status in ('open', 'cancelled')),
  -- 中止した日時（4-3）
  cancelled_at timestamptz,
  -- 管理者が非表示にした日時（4-3、14-3）
  hidden_at timestamptz,
  -- 主催者が「募集一覧」から削除した日時（4-3）【2026-11-30 ユーザーの決定】。主催者の一覧から隠すだけ。
  -- 終了・中止の判定は日時を使うため CHECK では書けず、関数（hide_my_event）で確かめる
  hidden_by_host_at timestamptz,
  -- 作成の二重送信の防止（4-3）
  client_request_id uuid not null,
  -- 作成の日時。回数を数える列のため clock_timestamp()（14-2）
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default now(),

  -- 終了は開始より後で、24時間以内（4-3、DB-04）
  constraint events_schedule_check
    check (ends_at > starts_at and ends_at - starts_at <= interval '24 hours'),
  -- 名古屋市のときだけ区がある（4-3）
  constraint events_ward_check
    check ((municipality = 'nagoya') = (ward is not null)),
  -- cancelled のときだけ cancelled_at がある（4-3）
  constraint events_cancelled_at_check
    check ((status = 'cancelled') = (cancelled_at is not null)),
  -- 主催者を検証する複合外部キーのため（4-3）
  constraint events_id_host_unique unique (id, host_id),
  -- 二重送信の防止（4-3）
  constraint events_client_request_unique unique (host_id, client_request_id)
);

-- 一覧・検索のページ分割（6-6。非表示・中止を除く部分）
create index events_list_idx on public.events (starts_at, id)
  where hidden_at is null and status <> 'cancelled';
-- 開催地での検索（6-6。同上）
create index events_area_idx on public.events (municipality, ward, starts_at)
  where hidden_at is null and status <> 'cancelled';
-- 主催した募集、退会・停止の処理（6-6、14-8 で残す）
create index events_host_starts_idx on public.events (host_id, starts_at);
-- 作成の回数（14-2、14-8）
create index events_host_created_idx on public.events (host_id, created_at);

alter table public.events enable row level security;


-- ---------------------------------------------------------------------
-- event_locations（06の4-4、14-1）
-- 詳細住所。MVPでは作成後に変更しない（M-02）
-- ---------------------------------------------------------------------
create table public.event_locations (
  -- 主キー、外部キー → events.id（4-4）
  event_id uuid primary key references public.events (id),
  -- 施設名。50文字まで。改行不可（4-4）
  venue_name text
    constraint event_locations_venue_name_check
      check (char_length(venue_name) <= 50 and venue_name !~ '[\r\n]'),
  -- 詳細住所。空白のみ不可。200文字まで。改行不可（4-4）
  address text not null
    constraint event_locations_address_check check (
      char_length(address) <= 200
      and address ~ '[^[:space:][:cntrl:]  ᠎ -‏ -  -⁯　﻿]'
      and address !~ '[\r\n]'
    ),
  -- 集合場所など。300文字まで。改行可（4-4）
  note text
    constraint event_locations_note_check check (char_length(note) <= 300),
  updated_at timestamptz not null default now()
);

alter table public.event_locations enable row level security;


-- ---------------------------------------------------------------------
-- event_photos（06の4-20、7-1）【2026-11-30 ユーザーの決定】
-- 募集の写真。1件に3枚まで、人物も可。載せる人が「写っている人の同意を得ています」を確かめる。
-- ファイルは Storage の非公開バケット event-photos に置き、この表はその記録（7-1）。期限付きURLで示す。
-- 保存は JPEG だけ。1枚ごとに、本体（長い辺1600px）と小さい版（320px、一覧のカード用）を置く。
-- 縮小と位置情報など（EXIF）の削除は画面で行い、Supabase に接続するときに Edge Functions でも
-- 描き直して消す（docs/13 の PR 3）。形式・容量はバケットの設定（supabase/config.toml、PR 0）でも制限する
-- ファイルの削除：主催者の退会・未認証アカウントの削除ではすぐ消す。管理者の非表示では、
-- 通報の控えと同じ期間（1年）残してから消す（06の4-20）
-- MVPでは作成後に変更しない（M-02。差し替えは編集を入れるときに決める）
-- ---------------------------------------------------------------------
create table public.event_photos (
  -- 主キー。ファイルの名前にも使う（7章）
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  -- 主催者。events から複製し、変更しない。Storage のポリシーで主催者を確かめるのに使う
  host_id uuid not null,
  -- 並び順。1〜3。3枚までを一意制約と合わせてDBで保証する
  sort_order smallint not null
    constraint event_photos_sort_order_check check (sort_order between 1 and 3),
  -- バケットの中の置き場所。<event_id>/<id>.jpg に限る（保存は JPEG だけ【2026-11-30 ユーザーの決定】）
  storage_path text not null,
  -- 大きさ。2MBまで（7章）
  byte_size integer not null
    constraint event_photos_byte_size_check check (byte_size between 1 and 2097152),
  -- 縮小後の大きさ。長い辺は1600px まで（画面の縮小と同じ）
  width smallint not null
    constraint event_photos_width_check check (width between 1 and 1600),
  height smallint not null
    constraint event_photos_height_check check (height between 1 and 1600),
  -- 小さい版（一覧のカード用）の置き場所。<event_id>/<id>_thumb.jpg に限る【2026-11-30 ユーザーの決定】
  thumbnail_path text not null,
  -- 小さい版の大きさ。長い辺は320px まで
  thumbnail_byte_size integer not null
    constraint event_photos_thumbnail_byte_size_check
      check (thumbnail_byte_size between 1 and 2097152),
  thumbnail_width smallint not null
    constraint event_photos_thumbnail_width_check check (thumbnail_width between 1 and 320),
  thumbnail_height smallint not null
    constraint event_photos_thumbnail_height_check check (thumbnail_height between 1 and 320),
  -- 「写っている人の同意を得ています」を確かめた日時。必須
  consent_confirmed_at timestamptz not null,
  created_at timestamptz not null default now(),

  -- 主催者のなりすましを防ぐ複合外部キー（4-5 と同じ形）
  constraint event_photos_event_host_fkey
    foreign key (event_id, host_id) references public.events (id, host_id),
  constraint event_photos_sort_order_unique unique (event_id, sort_order),
  constraint event_photos_storage_path_check
    check (storage_path = event_id::text || '/' || id::text || '.jpg'),
  constraint event_photos_thumbnail_path_check
    check (thumbnail_path = event_id::text || '/' || id::text || '_thumb.jpg')
);
-- 募集ごとの写真は (event_id, sort_order) の一意制約のインデックスで引く。
-- 置き場所は id から決まるため、置き場所の一意は主キーで保たれる

alter table public.event_photos enable row level security;


-- ---------------------------------------------------------------------
-- event_participants（06の4-5、14-1・14-2）
-- 参加申請・参加状態。申請の履歴を兼ねる（M-14、14-2）
-- ---------------------------------------------------------------------
create table public.event_participants (
  -- 主キー（4-5）
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  -- 主催者。events から複製し、変更しない（4-5）
  host_id uuid not null,
  -- 申請者。外部キー → users.id（4-5）
  user_id uuid not null references public.users (id),
  -- この募集への何回目の申請か。1〜3（4-5、Q-14）
  attempt_no smallint not null
    constraint event_participants_attempt_no_check check (attempt_no between 1 and 3),
  -- 申請の状態（4-5）
  -- 初期値は置かない（関数が設定する）【2026-11-30 ユーザーの決定】
  status text not null
    constraint event_participants_status_check check (
      status in ('pending', 'approved', 'rejected', 'cancelled', 'revoked', 'retracted')
    ),
  -- 申請の日時。回数を数える列のため clock_timestamp()（14-2）
  applied_at timestamptz not null default clock_timestamp(),
  -- 承認・却下の日時（4-5）
  decided_at timestamptz,
  -- キャンセルの日時（4-5）
  cancelled_at timestamptz,
  -- 承認を取り消した日時（4-5）
  revoked_at timestamptz,
  -- 取り消しの理由（4-5、4-19）
  revoke_reason text
    constraint event_participants_revoke_reason_check check (revoke_reason in (
      'mistaken_approval', 'not_matching', 'safety', 'event_changed', 'other'
    )),
  -- 取り下げた日時（4-5）
  retracted_at timestamptz,
  -- 本人が「応募一覧」から削除した日時（4-5）【2026-11-30 ユーザーの決定】
  -- 行は消さず、本人の一覧（get_my_participations）だけから隠す。主催者の応募者一覧・回数の数え方は変えない。
  -- 削除できるのは rejected・cancelled・retracted・revoked と、終了・中止・非表示の募集の行。
  -- 募集の終了は日時で決まるため CHECK では表せず、関数（hide_my_participation、docs/13 の PR 4）で検証する
  hidden_by_user_at timestamptz,
  updated_at timestamptz not null default now(),

  -- 主催者のなりすましを防ぐ複合外部キー（4-5）
  constraint event_participants_event_host_fkey
    foreign key (event_id, host_id) references public.events (id, host_id),
  -- 主催者は自分の募集に申請できない（4-5）
  constraint event_participants_not_host_check check (user_id <> host_id),
  -- 状態と日時・理由の組み合わせ（4-5 の表）
  constraint event_participants_decided_at_check check (
    (status in ('approved', 'rejected', 'cancelled', 'revoked')) = (decided_at is not null)
  ),
  constraint event_participants_cancelled_at_check check (
    (status = 'cancelled') = (cancelled_at is not null)
  ),
  constraint event_participants_revoked_check check (
    (status = 'revoked') = (revoked_at is not null)
    and (status = 'revoked') = (revoke_reason is not null)
  ),
  constraint event_participants_retracted_at_check check (
    (status = 'retracted') = (retracted_at is not null)
  ),
  -- 合計3回までをDBで保証する（4-5、Q-14）
  constraint event_participants_attempt_unique unique (event_id, user_id, attempt_no)
);

-- 有効な申請は1件（4-5、6-6）。住所の閲覧判定にも使う
create unique index event_participants_active_unique
  on public.event_participants (event_id, user_id)
  where status in ('pending', 'approved');
-- 承認済み人数（6-6）
create index event_participants_approved_idx
  on public.event_participants (event_id)
  where status = 'approved';
-- 自分の申請、退会・停止の処理（6-6）
create index event_participants_user_status_idx
  on public.event_participants (user_id, status);
-- 申請の回数（14-2、14-8）
create index event_participants_user_applied_idx
  on public.event_participants (user_id, applied_at);
-- (host_id, user_id) は profile_details の閲覧判定用のため、MVPでは作らない（14-8）

alter table public.event_participants enable row level security;


-- ---------------------------------------------------------------------
-- conversations（06の4-7、14-1・14-4）
-- 会話。既読の位置（M-09）を加える
-- ---------------------------------------------------------------------
create table public.conversations (
  -- 主キー（4-7）
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  host_id uuid not null,
  -- 問い合わせた人。外部キー → users.id（4-7）
  inquirer_id uuid not null references public.users (id),
  -- 会話を始めた人。開始の回数にも使う（4-7、14-1）
  started_by uuid not null,
  -- 開始の日時。回数を数える列のため clock_timestamp()（14-2）
  created_at timestamptz not null default clock_timestamp(),
  -- 最後のメッセージの日時。メッセージがない間は空（4-7）
  last_message_at timestamptz,
  -- 主催者・問い合わせた人がそれぞれ最後に読んだ seq（14-1、14-4）。SELECT の権限を与えない
  host_last_read_seq bigint not null default 0
    constraint conversations_host_last_read_seq_check check (host_last_read_seq >= 0),
  inquirer_last_read_seq bigint not null default 0
    constraint conversations_inquirer_last_read_seq_check check (inquirer_last_read_seq >= 0),

  -- 主催者のなりすましを防ぐ複合外部キー（4-7）
  constraint conversations_event_host_fkey
    foreign key (event_id, host_id) references public.events (id, host_id),
  -- 主催者と問い合わせた人は別の人（4-7）
  constraint conversations_not_host_check check (inquirer_id <> host_id),
  -- 始めた人は当事者のどちらか（4-7）
  constraint conversations_started_by_check check (started_by in (host_id, inquirer_id)),
  -- 会話は募集と問い合わせた人ごとに1つ（4-7、Q-21）
  constraint conversations_event_inquirer_unique unique (event_id, inquirer_id)
);

-- 会話一覧、当事者の判定（6-6）
create index conversations_host_idx on public.conversations (host_id, last_message_at);
create index conversations_inquirer_idx on public.conversations (inquirer_id, last_message_at);
-- 開始の回数（14-2、14-8）
create index conversations_started_by_idx on public.conversations (started_by, created_at);

alter table public.conversations enable row level security;


-- ---------------------------------------------------------------------
-- messages（06の4-8、14-1）
-- MVPでは hidden_at を作らない（M-08）
-- ---------------------------------------------------------------------
create table public.messages (
  -- 主キー（4-8）
  id uuid primary key default gen_random_uuid(),
  -- 連番。一意。会話の中の順序を決める（4-8）
  seq bigint generated always as identity
    constraint messages_seq_unique unique,
  -- 外部キー → conversations.id（4-8）
  conversation_id uuid not null references public.conversations (id),
  -- 送信者。送信関数が auth.uid() を設定する。当事者であることはトリガーで確認（4-8、5-7）
  sender_id uuid not null references public.users (id),
  -- 空白のみ不可。1,000文字まで。改行可（4-8）
  body text not null
    constraint messages_body_check check (
      char_length(body) <= 1000
      and body ~ '[^[:space:][:cntrl:]  ᠎ -‏ -  -⁯　﻿]'
    ),
  -- 二重送信の防止（4-8）
  client_request_id uuid not null,
  -- 送信の日時。clock_timestamp()（4章の冒頭、5-6）
  created_at timestamptz not null default clock_timestamp(),

  constraint messages_client_request_unique unique (sender_id, client_request_id)
);

-- 会話の表示（6-6）
create index messages_conversation_seq_idx on public.messages (conversation_id, seq);
-- 送信回数（6-6、5-6）
create index messages_sender_created_idx on public.messages (sender_id, created_at);

alter table public.messages enable row level security;


-- ---------------------------------------------------------------------
-- blocks（06の4-9、14-1）
-- 追加・解除は関数だけで行う（5-3）
-- ---------------------------------------------------------------------
create table public.blocks (
  blocker_id uuid not null references public.users (id),
  blocked_id uuid not null references public.users (id),
  created_at timestamptz not null default now(),

  constraint blocks_pkey primary key (blocker_id, blocked_id),
  -- 自分をブロックできない（4-9）
  constraint blocks_not_self_check check (blocker_id <> blocked_id)
);

-- 双方向の判定（6-6）
create index blocks_blocked_idx on public.blocks (blocked_id);

alter table public.blocks enable row level security;


-- ---------------------------------------------------------------------
-- notifications（06の4-11、14-1）
-- MVPの type から event_changed・event_unhidden を除き、changed_fields を作らない（M-02・M-08）
-- ---------------------------------------------------------------------
create table public.notifications (
  -- 主キー（4-11）
  id uuid primary key default gen_random_uuid(),
  -- 受信者。外部キー → users.id（4-11）
  user_id uuid not null references public.users (id),
  -- 通知の種類（4-11、14-1）
  type text not null
    constraint notifications_type_check check (type in (
      'application_received', 'participation_cancelled', 'approval_revoked',
      'application_approved', 'application_rejected', 'event_cancelled', 'event_hidden'
    )),
  -- 外部キー → events.id（4-11）
  event_id uuid references public.events (id),
  -- 外部キー → event_participants.id（4-11）
  participant_id uuid references public.event_participants (id),
  -- 重複防止の鍵（4-11、5-13）
  dedupe_key text not null,
  read_at timestamptz,
  -- 本人が削除した日時（4-11）【2026-11-30 ユーザーの決定】
  -- 行を消すと重複防止の鍵（dedupe_key）も消え、同じ通知が再び作られ得るため、行は残して本人に返さない。
  -- 90日の削除（14-6）は、この列によらず created_at で行う
  deleted_at timestamptz,
  created_at timestamptz not null default now(),

  -- 種類ごとに必要な列（4-11 の表）。どの種類も event_id は必須
  constraint notifications_event_id_check check (event_id is not null),
  constraint notifications_participant_id_check check (
    (type in (
      'application_received', 'participation_cancelled', 'approval_revoked',
      'application_approved', 'application_rejected'
    )) = (participant_id is not null)
  ),
  constraint notifications_dedupe_unique unique (user_id, dedupe_key)
);

-- 通知一覧（6-6）
create index notifications_user_created_idx on public.notifications (user_id, created_at);
-- 未読の件数（6-6）。削除した通知は数えない
create index notifications_unread_idx on public.notifications (user_id)
  where read_at is null and deleted_at is null;
-- 期限後の削除（6-6、14-6 の90日）
create index notifications_created_idx on public.notifications (created_at);

alter table public.notifications enable row level security;


-- ---------------------------------------------------------------------
-- reports（06の4-10、14-1・14-6）
-- MVPでは redacted_at を作らず、控え（snapshot）を必須にする（14-1）
-- ---------------------------------------------------------------------
create table private.reports (
  -- 主キー（4-10）
  id uuid primary key default gen_random_uuid(),
  -- 通報した人。外部キー → users.id（4-10）
  reporter_id uuid not null references public.users (id),
  -- 通報された人（募集は主催者、メッセージは送信者）（4-10）
  subject_user_id uuid not null references public.users (id),
  -- 対象。ちょうど1つに値がある（4-10）
  reported_user_id uuid references public.users (id),
  event_id uuid references public.events (id),
  message_id uuid references public.messages (id),
  -- 理由（4-10、4-19）
  reason text not null
    constraint reports_reason_check check (reason in (
      'harassment', 'solicitation', 'false_information', 'dating',
      'dangerous_or_illegal', 'personal_information', 'other'
    )),
  -- 補足。500文字まで。改行可（4-10）
  detail text
    constraint reports_detail_check check (char_length(detail) <= 500),
  -- open / in_progress / resolved / dismissed（4-10）
  -- 初期値は置かない（関数が設定する）【2026-11-30 ユーザーの決定】
  status text not null
    constraint reports_status_check
      check (status in ('open', 'in_progress', 'resolved', 'dismissed')),
  -- 通報時の対象の控え。DB側で作る。住所と画像は含めない。MVPでは必須（4-10、14-1）
  snapshot jsonb not null,
  -- 控えの形式の版（4-10）
  snapshot_version smallint not null,
  -- 最後に対応した管理者。外部キー → users.id（4-10）【2026-11-30 ユーザーの決定】
  handled_by uuid references public.users (id),
  -- 対応が終わった日時（4-10）
  handled_at timestamptz,
  -- 対応の記録。500文字まで。改行可（4-10）【2026-11-30 ユーザーの決定】
  resolution_note text
    constraint reports_resolution_note_check check (char_length(resolution_note) <= 500),
  -- 通報の日時。回数を数える列のため clock_timestamp()（14-2）
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default now(),

  -- 自分自身・自分の募集・自分のメッセージは通報できない（4-10）
  constraint reports_not_self_check check (subject_user_id <> reporter_id),
  -- 対象はちょうど1つ（4-10）
  constraint reports_one_target_check
    check (num_nonnulls(reported_user_id, event_id, message_id) = 1),
  -- resolved・dismissed のときだけ handled_at がある（4-10）
  constraint reports_handled_at_check
    check ((status in ('resolved', 'dismissed')) = (handled_at is not null))
);

-- 同じ人・同じ対象で、対応が終わっていない通報は1件まで（4-10）
create unique index reports_open_user_unique on private.reports (reporter_id, reported_user_id)
  where status in ('open', 'in_progress') and reported_user_id is not null;
create unique index reports_open_event_unique on private.reports (reporter_id, event_id)
  where status in ('open', 'in_progress') and event_id is not null;
create unique index reports_open_message_unique on private.reports (reporter_id, message_id)
  where status in ('open', 'in_progress') and message_id is not null;
-- 通報の一覧、対象者ごとの確認（6-6）
create index reports_status_created_idx on private.reports (status, created_at);
create index reports_subject_created_idx on private.reports (subject_user_id, created_at);
-- 通報の回数（14-2、14-8）
create index reports_reporter_created_idx on private.reports (reporter_id, created_at);
-- handled_at（redacted_at が空の部分）は控えを消す処理のため、MVPでは作らない（14-6・14-8）

alter table private.reports enable row level security;


-- ---------------------------------------------------------------------
-- moderation_actions（06の4-12、14-1）
-- MVPの action は suspend・unsuspend・hide_event・cancel_event_by_suspension だけ。
-- message_id・redacted_at を作らない（14-1）
-- ---------------------------------------------------------------------
create table private.moderation_actions (
  -- 主キー。連番（4-12）
  id bigint generated always as identity primary key,
  -- 措置をした管理者。外部キー → users.id（4-12）
  admin_id uuid not null references public.users (id),
  -- 対象の利用者。外部キー → users.id（4-12）
  target_user_id uuid not null references public.users (id),
  -- 措置の種類（4-12、4-19、14-1）
  action text not null
    constraint moderation_actions_action_check check (action in (
      'suspend', 'unsuspend', 'hide_event', 'cancel_event_by_suspension'
    )),
  -- 分類（4-12、4-19）
  reason_code text
    constraint moderation_actions_reason_code_value_check check (reason_code in (
      'harassment', 'solicitation', 'false_information', 'dating',
      'dangerous_or_illegal', 'personal_information', 'other'
    )),
  -- 補足。500文字まで。改行可（4-12）
  reason_note text
    constraint moderation_actions_reason_note_length_check check (char_length(reason_note) <= 500),
  -- 非表示・中止の対象の募集（4-12）
  event_id uuid references public.events (id),
  -- 対象の通報（4-12）
  report_id uuid references private.reports (id),
  created_at timestamptz not null default now(),

  -- 管理者が自分を対象にできない（4-12）
  constraint moderation_actions_not_self_check check (target_user_id <> admin_id),
  -- 分類は解除以外で必須（4-12。非表示の取り消しはMVPにない）
  constraint moderation_actions_reason_code_check
    check ((action = 'unsuspend') or reason_code is not null),
  -- 補足は利用停止・解除で必須（4-12）
  constraint moderation_actions_reason_note_check
    check (action not in ('suspend', 'unsuspend') or reason_note is not null),
  -- 募集の措置のときだけ event_id がある（4-12）
  constraint moderation_actions_event_id_check check (
    (action in ('hide_event', 'cancel_event_by_suspension')) = (event_id is not null)
  )
);

-- 措置の履歴（6-6）
create index moderation_actions_target_idx on private.moderation_actions (target_user_id, id);

alter table private.moderation_actions enable row level security;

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
