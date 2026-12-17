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
