-- ============================================================================
-- 多通路訂單統整出貨小工具 (Order Hub) — Supabase 資料庫與安全性規則 (RLS)
-- 共用專案版（已加上 order_hub_ 前綴，不會與 bakery-studio-tool 資料表衝突）
-- ============================================================================
-- 使用方式：
-- 1. 點進你的 bakery-studio-tool 專案 -> 左側選單「SQL Editor」->「New query」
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

-- 3. 啟用 Row Level Security (RLS)，強制不同業者資料完全隔離
alter table public.order_hub_states enable row level security;

drop policy if exists "Order Hub: vendors can view own state" on public.order_hub_states;
drop policy if exists "Order Hub: vendors can insert own state" on public.order_hub_states;
drop policy if exists "Order Hub: vendors can update own state" on public.order_hub_states;
drop policy if exists "Order Hub: vendors can delete own state" on public.order_hub_states;

create policy "Order Hub: vendors can view own state"
  on public.order_hub_states
  for select
  to authenticated
  using (auth.uid() = user_id);

create policy "Order Hub: vendors can insert own state"
  on public.order_hub_states
  for insert
  to authenticated
  with check (auth.uid() = user_id);

create policy "Order Hub: vendors can update own state"
  on public.order_hub_states
  for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "Order Hub: vendors can delete own state"
  on public.order_hub_states
  for delete
  to authenticated
  using (auth.uid() = user_id);

-- 4. 權限設定（未登入 anon 無法直接存取，僅 authenticated 可透過 RLS 存取自己資料）
revoke all on public.order_hub_states from anon;
grant select, insert, update, delete on public.order_hub_states to authenticated;

-- ============================================================================
-- 5. Muse 每日製作排程專屬唯讀同步表（完全不含任何客人個資，僅存排程與待出貨筆數）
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
  using (auth.uid() = user_id);

create policy "Order Hub Muse: vendors can insert own feed"
  on public.order_hub_muse_feeds
  for insert
  to authenticated
  with check (auth.uid() = user_id);

create policy "Order Hub Muse: vendors can update own feed"
  on public.order_hub_muse_feeds
  for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "Order Hub Muse: vendors can delete own feed"
  on public.order_hub_muse_feeds
  for delete
  to authenticated
  using (auth.uid() = user_id);

-- anon 不可直接讀取資料表，僅能透過下方唯讀 RPC 憑專屬 feed_token 查詢單日排程
revoke all on public.order_hub_muse_feeds from anon;
grant select, insert, update, delete on public.order_hub_muse_feeds to authenticated;

-- 6. 提供給 Muse 每日定時抓取的唯讀 RPC（STABLE 支援 GET / POST，預設回傳台灣今日排程）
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

