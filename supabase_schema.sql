-- ============================================================================
-- 多通路訂單統整出貨小工具 (Order Hub) — Supabase 資料庫與安全性規則 (RLS)
-- 共用專案版（已加上 order_hub_ 前綴，不會與 bakery-studio-tool 資料表衝突）
-- ============================================================================
-- 使用方式：
-- 1. 點進你的 Supabase 專案 -> 左側選單「SQL Editor」->「New query」
-- 2. 將以下全部內容貼上並點擊「Run」執行
-- 3. 確認執行結果顯示 Success 即可
-- ============================================================================

-- 1. 建立 Order Hub 專用的各業者雲端狀態表（以 auth.users.id 隔離）
create table if not exists public.order_hub_states (
  user_id uuid primary key references auth.users(id) on delete cascade,
  store_name text not null default '',
  state jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.order_hub_states is 'Order Hub 各業者獨立的訂單、庫存、支出與系統設定狀態表';
comment on column public.order_hub_states.user_id is '對應 Supabase Auth 的使用者 UUID';
comment on column public.order_hub_states.store_name is '業者／店家顯示名稱';
comment on column public.order_hub_states.state is '完整前端狀態 JSON（orders, inventory, expenses, settings 等）';

-- 2. 自動更新 updated_at 欄位的觸發函式
create or replace function public.set_order_hub_states_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_order_hub_states_updated_at on public.order_hub_states;
create trigger trg_order_hub_states_updated_at
  before update on public.order_hub_states
  for each row
  execute function public.set_order_hub_states_updated_at();

-- ============================================================================
-- 3. 邀請碼與已開通帳號管理表（強制未輸入邀請碼者無法讀寫系統資料）
-- ============================================================================
create table if not exists public.order_hub_invite_codes (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  label text not null default '',
  is_active boolean not null default true,
  max_uses integer check (max_uses is null or max_uses > 0),
  used_count integer not null default 0 check (used_count >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint order_hub_invite_codes_code_norm check (code = upper(btrim(code)) and length(code) between 4 and 32)
);

comment on table public.order_hub_invite_codes is 'Order Hub 新帳號開通邀請碼清單（僅管理員可透過 RPC 檢視、新增、修改與刪除）';

create or replace function public.set_order_hub_invite_codes_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_order_hub_invite_codes_updated_at on public.order_hub_invite_codes;
create trigger trg_order_hub_invite_codes_updated_at
  before update on public.order_hub_invite_codes
  for each row
  execute function public.set_order_hub_invite_codes_updated_at();

alter table public.order_hub_invite_codes enable row level security;
revoke all on public.order_hub_invite_codes from anon, authenticated;

create table if not exists public.order_hub_approved_users (
  user_id uuid primary key references auth.users(id) on delete cascade,
  is_admin boolean not null default false,
  invited_by_code text not null default '',
  approved_at timestamptz not null default now()
);

comment on table public.order_hub_approved_users is 'Order Hub 已透過邀請碼開通的帳號與管理員權限表';

alter table public.order_hub_approved_users enable row level security;
drop policy if exists "Order Hub Approved: users can view own approval" on public.order_hub_approved_users;
create policy "Order Hub Approved: users can view own approval"
  on public.order_hub_approved_users
  for select
  to authenticated
  using (auth.uid() = user_id);

revoke all on public.order_hub_approved_users from anon;
revoke insert, update, delete on public.order_hub_approved_users from authenticated;
grant select on public.order_hub_approved_users to authenticated;

-- 權限檢查輔助函式（供 RLS 與 RPC 使用）
create or replace function public.is_order_hub_user_approved()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.order_hub_approved_users u
    where u.user_id = auth.uid()
  );
$$;

create or replace function public.is_order_hub_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.order_hub_approved_users u
    where u.user_id = auth.uid()
      and u.is_admin = true
  );
$$;

revoke all on function public.is_order_hub_user_approved() from public;
grant execute on function public.is_order_hub_user_approved() to authenticated;
revoke all on function public.is_order_hub_admin() from public;
grant execute on function public.is_order_hub_admin() to authenticated;

-- 既有用戶自動開通（避免升級時影響已在使用系統的帳號）
insert into public.order_hub_approved_users (user_id, is_admin, invited_by_code)
select s.user_id, false, 'EXISTING_USER'
from public.order_hub_states s
on conflict (user_id) do nothing;

-- 若尚未指定任何管理員，自動將最早建立資料的業者設為管理員
do $$
declare
  v_first_uid uuid;
begin
  if not exists (select 1 from public.order_hub_approved_users where is_admin = true) then
    select s.user_id into v_first_uid
    from public.order_hub_states s
    order by s.created_at asc
    limit 1;

    if v_first_uid is null then
      select u.id into v_first_uid
      from auth.users u
      order by u.created_at asc
      limit 1;
    end if;

    if v_first_uid is not null then
      insert into public.order_hub_approved_users (user_id, is_admin, invited_by_code)
      values (v_first_uid, true, 'ADMIN_BOOTSTRAP')
      on conflict (user_id) do update set is_admin = true;
    end if;
  end if;
end $$;

-- 若尚未建立任何邀請碼，預設建立一組初始邀請碼（之後可直接於網頁「個人資訊 → 邀請碼管理」修改或刪除）
insert into public.order_hub_invite_codes (code, label, is_active, max_uses)
select 'BAKE2026', '預設邀請碼（可於網頁個人資訊修改）', true, null
where not exists (select 1 from public.order_hub_invite_codes);

-- 4. 啟用 Row Level Security (RLS)，強制不同業者隔離且須為已開通帳號
alter table public.order_hub_states enable row level security;

drop policy if exists "Order Hub: vendors can view own state" on public.order_hub_states;
drop policy if exists "Order Hub: vendors can insert own state" on public.order_hub_states;
drop policy if exists "Order Hub: vendors can update own state" on public.order_hub_states;
drop policy if exists "Order Hub: vendors can delete own state" on public.order_hub_states;

create policy "Order Hub: vendors can view own state"
  on public.order_hub_states
  for select
  to authenticated
  using (auth.uid() = user_id and public.is_order_hub_user_approved());

create policy "Order Hub: vendors can insert own state"
  on public.order_hub_states
  for insert
  to authenticated
  with check (auth.uid() = user_id and public.is_order_hub_user_approved());

create policy "Order Hub: vendors can update own state"
  on public.order_hub_states
  for update
  to authenticated
  using (auth.uid() = user_id and public.is_order_hub_user_approved())
  with check (auth.uid() = user_id and public.is_order_hub_user_approved());

create policy "Order Hub: vendors can delete own state"
  on public.order_hub_states
  for delete
  to authenticated
  using (auth.uid() = user_id and public.is_order_hub_user_approved());

-- 權限設定（未登入 anon 無法直接存取，僅已開通 authenticated 可透過 RLS 存取自己資料）
revoke all on public.order_hub_states from anon;
grant select, insert, update, delete on public.order_hub_states to authenticated;

-- ============================================================================
-- 5. 邀請碼驗證與管理員 CRUD RPC
-- ============================================================================

-- 5.1 查詢目前登入者的開通與管理員狀態
create or replace function public.get_order_hub_access_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_row public.order_hub_approved_users%rowtype;
begin
  if auth.uid() is null then
    return jsonb_build_object('approved', false, 'is_admin', false);
  end if;

  select * into v_row
  from public.order_hub_approved_users
  where user_id = auth.uid();

  if not found then
    return jsonb_build_object('approved', false, 'is_admin', false);
  end if;

  return jsonb_build_object(
    'approved', true,
    'is_admin', v_row.is_admin,
    'invited_by_code', v_row.invited_by_code,
    'approved_at', v_row.approved_at
  );
end;
$$;

-- 5.2 新帳號輸入邀請碼開通
create or replace function public.redeem_order_hub_invite_code(input_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_norm text := upper(btrim(coalesce(input_code, '')));
  v_code public.order_hub_invite_codes%rowtype;
  v_existing public.order_hub_approved_users%rowtype;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;

  select * into v_existing
  from public.order_hub_approved_users
  where user_id = v_uid;

  if found then
    return jsonb_build_object(
      'ok', true,
      'already_approved', true,
      'is_admin', v_existing.is_admin
    );
  end if;

  if length(v_norm) < 4 then
    return jsonb_build_object('ok', false, 'error', 'invalid_code');
  end if;

  select * into v_code
  from public.order_hub_invite_codes
  where code = v_norm
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'invalid_code');
  end if;

  if not v_code.is_active then
    return jsonb_build_object('ok', false, 'error', 'inactive_code');
  end if;

  if v_code.max_uses is not null and v_code.used_count >= v_code.max_uses then
    return jsonb_build_object('ok', false, 'error', 'code_exhausted');
  end if;

  update public.order_hub_invite_codes
  set used_count = used_count + 1
  where id = v_code.id;

  insert into public.order_hub_approved_users (user_id, is_admin, invited_by_code)
  values (v_uid, false, v_code.code)
  on conflict (user_id) do nothing;

  return jsonb_build_object(
    'ok', true,
    'already_approved', false,
    'is_admin', false,
    'code', v_code.code
  );
end;
$$;

-- 5.3 管理員：列出所有邀請碼
create or replace function public.admin_list_order_hub_invite_codes()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_result jsonb;
begin
  if not public.is_order_hub_admin() then
    raise exception 'forbidden: admin only';
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', c.id,
        'code', c.code,
        'label', c.label,
        'is_active', c.is_active,
        'max_uses', c.max_uses,
        'used_count', c.used_count,
        'created_at', c.created_at,
        'updated_at', c.updated_at
      )
      order by c.created_at desc
    ),
    '[]'::jsonb
  )
  into v_result
  from public.order_hub_invite_codes c;

  return v_result;
end;
$$;

-- 5.4 管理員：新增邀請碼
create or replace function public.admin_create_order_hub_invite_code(
  p_code text,
  p_label text default '',
  p_max_uses integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_norm text := upper(btrim(coalesce(p_code, '')));
  v_label text := btrim(coalesce(p_label, ''));
  v_row public.order_hub_invite_codes%rowtype;
begin
  if not public.is_order_hub_admin() then
    raise exception 'forbidden: admin only';
  end if;

  if length(v_norm) < 4 or length(v_norm) > 32 then
    return jsonb_build_object('ok', false, 'error', 'invalid_length');
  end if;

  if v_norm ~ '\s' then
    return jsonb_build_object('ok', false, 'error', 'no_spaces');
  end if;

  if p_max_uses is not null and p_max_uses <= 0 then
    return jsonb_build_object('ok', false, 'error', 'invalid_max_uses');
  end if;

  begin
    insert into public.order_hub_invite_codes (code, label, is_active, max_uses)
    values (v_norm, left(v_label, 80), true, p_max_uses)
    returning * into v_row;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'error', 'duplicate_code');
  end;

  return jsonb_build_object(
    'ok', true,
    'item', jsonb_build_object(
      'id', v_row.id,
      'code', v_row.code,
      'label', v_row.label,
      'is_active', v_row.is_active,
      'max_uses', v_row.max_uses,
      'used_count', v_row.used_count,
      'created_at', v_row.created_at,
      'updated_at', v_row.updated_at
    )
  );
end;
$$;

-- 5.5 管理員：修改既有邀請碼（可改代碼、備註、啟用狀態、使用上限）
create or replace function public.admin_update_order_hub_invite_code(
  p_id uuid,
  p_code text,
  p_label text default '',
  p_is_active boolean default true,
  p_max_uses integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_norm text := upper(btrim(coalesce(p_code, '')));
  v_label text := btrim(coalesce(p_label, ''));
  v_row public.order_hub_invite_codes%rowtype;
begin
  if not public.is_order_hub_admin() then
    raise exception 'forbidden: admin only';
  end if;

  if p_id is null then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  if length(v_norm) < 4 or length(v_norm) > 32 then
    return jsonb_build_object('ok', false, 'error', 'invalid_length');
  end if;

  if v_norm ~ '\s' then
    return jsonb_build_object('ok', false, 'error', 'no_spaces');
  end if;

  if p_max_uses is not null and p_max_uses <= 0 then
    return jsonb_build_object('ok', false, 'error', 'invalid_max_uses');
  end if;

  begin
    update public.order_hub_invite_codes
    set
      code = v_norm,
      label = left(v_label, 80),
      is_active = coalesce(p_is_active, true),
      max_uses = p_max_uses
    where id = p_id
    returning * into v_row;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'error', 'duplicate_code');
  end;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  return jsonb_build_object(
    'ok', true,
    'item', jsonb_build_object(
      'id', v_row.id,
      'code', v_row.code,
      'label', v_row.label,
      'is_active', v_row.is_active,
      'max_uses', v_row.max_uses,
      'used_count', v_row.used_count,
      'created_at', v_row.created_at,
      'updated_at', v_row.updated_at
    )
  );
end;
$$;

-- 5.6 管理員：刪除邀請碼（不影響已開通帳號）
create or replace function public.admin_delete_order_hub_invite_code(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_order_hub_admin() then
    raise exception 'forbidden: admin only';
  end if;

  delete from public.order_hub_invite_codes where id = p_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.get_order_hub_access_status() from public;
grant execute on function public.get_order_hub_access_status() to authenticated;

revoke all on function public.redeem_order_hub_invite_code(text) from public;
grant execute on function public.redeem_order_hub_invite_code(text) to authenticated;

revoke all on function public.admin_list_order_hub_invite_codes() from public;
grant execute on function public.admin_list_order_hub_invite_codes() to authenticated;

revoke all on function public.admin_create_order_hub_invite_code(text, text, integer) from public;
grant execute on function public.admin_create_order_hub_invite_code(text, text, integer) to authenticated;

revoke all on function public.admin_update_order_hub_invite_code(uuid, text, text, boolean, integer) from public;
grant execute on function public.admin_update_order_hub_invite_code(uuid, text, text, boolean, integer) to authenticated;

revoke all on function public.admin_delete_order_hub_invite_code(uuid) from public;
grant execute on function public.admin_delete_order_hub_invite_code(uuid) to authenticated;

-- ============================================================================
-- 6. Muse 每日製作排程專屬唯讀同步表（完全不含任何客人個資，僅存排程與待出貨筆數）
-- ============================================================================
create table if not exists public.order_hub_muse_feeds (
  user_id uuid primary key references auth.users(id) on delete cascade,
  feed_token text not null unique,
  enabled boolean not null default true,
  timezone text not null default 'Asia/Taipei',
  schedule_by_date jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

comment on table public.order_hub_muse_feeds is 'Order Hub 提供給 Muse 讀取的去個資每日製作排程快取表（僅含日期、待出貨筆數、工作順序/階段/品項/數量/備註/完成狀態）';
comment on column public.order_hub_muse_feeds.feed_token is '業者專屬隨機唯讀存取權杖，可隨時於前端重置或停用';
comment on column public.order_hub_muse_feeds.schedule_by_date is '以 YYYY-MM-DD 為鍵值的每日去個資排程 JSON 物件';

create or replace function public.set_order_hub_muse_feeds_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_order_hub_muse_feeds_updated_at on public.order_hub_muse_feeds;
create trigger trg_order_hub_muse_feeds_updated_at
  before update on public.order_hub_muse_feeds
  for each row
  execute function public.set_order_hub_muse_feeds_updated_at();

alter table public.order_hub_muse_feeds enable row level security;

drop policy if exists "Order Hub Muse: vendors can view own feed" on public.order_hub_muse_feeds;
drop policy if exists "Order Hub Muse: vendors can insert own feed" on public.order_hub_muse_feeds;
drop policy if exists "Order Hub Muse: vendors can update own feed" on public.order_hub_muse_feeds;
drop policy if exists "Order Hub Muse: vendors can delete own feed" on public.order_hub_muse_feeds;

create policy "Order Hub Muse: vendors can view own feed"
  on public.order_hub_muse_feeds
  for select
  to authenticated
  using (auth.uid() = user_id and public.is_order_hub_user_approved());

create policy "Order Hub Muse: vendors can insert own feed"
  on public.order_hub_muse_feeds
  for insert
  to authenticated
  with check (auth.uid() = user_id and public.is_order_hub_user_approved());

create policy "Order Hub Muse: vendors can update own feed"
  on public.order_hub_muse_feeds
  for update
  to authenticated
  using (auth.uid() = user_id and public.is_order_hub_user_approved())
  with check (auth.uid() = user_id and public.is_order_hub_user_approved());

create policy "Order Hub Muse: vendors can delete own feed"
  on public.order_hub_muse_feeds
  for delete
  to authenticated
  using (auth.uid() = user_id and public.is_order_hub_user_approved());

-- anon 不可直接讀取資料表，僅能透過下方唯讀 RPC 憑專屬 feed_token 查詢單日排程
revoke all on public.order_hub_muse_feeds from anon;
grant select, insert, update, delete on public.order_hub_muse_feeds to authenticated;

-- 7. 提供給 Muse 每日定時抓取的唯讀 RPC（STABLE 支援 GET / POST，預設回傳台灣今日排程）
create or replace function public.get_order_hub_muse_schedule(
  feed_token text,
  target_date text default null,
  apikey text default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_feed public.order_hub_muse_feeds%rowtype;
  v_tz text;
  v_date text;
  v_day jsonb;
begin
  if feed_token is null or length(trim(feed_token)) < 16 then
    return jsonb_build_object('error', 'invalid_token');
  end if;

  select *
    into v_feed
    from public.order_hub_muse_feeds f
   where f.feed_token = trim(get_order_hub_muse_schedule.feed_token)
     and f.enabled = true
   limit 1;

  if not found then
    return jsonb_build_object('error', 'invalid_or_disabled_token');
  end if;

  v_tz := coalesce(nullif(trim(v_feed.timezone), ''), 'Asia/Taipei');
  if target_date is not null and trim(target_date) ~ '^\d{4}-\d{2}-\d{2}$' then
    v_date := trim(target_date);
  else
    v_date := to_char(now() at time zone v_tz, 'YYYY-MM-DD');
  end if;

  v_day := v_feed.schedule_by_date -> v_date;
  if v_day is null then
    return jsonb_build_object(
      'date', v_date,
      'shipping_due', 0,
      'tasks', '[]'::jsonb
    );
  end if;

  return v_day;
end;
$$;

revoke all on function public.get_order_hub_muse_schedule(text, text, text) from public;
grant execute on function public.get_order_hub_muse_schedule(text, text, text) to anon, authenticated;

-- ============================================================================
-- （選用）若想手動指定某個 Email 為管理員，可單獨執行下面這段（改成你的 Email）：
-- ============================================================================
-- insert into public.order_hub_approved_users (user_id, is_admin, invited_by_code)
-- select id, true, 'MANUAL_ADMIN'
-- from auth.users
-- where lower(email) = lower('your-admin-email@example.com')
-- on conflict (user_id) do update set is_admin = true;
