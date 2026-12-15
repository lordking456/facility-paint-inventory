-- Facility Paint Inventory - Supabase PostgreSQL schema
-- Run in Supabase Dashboard > SQL Editor as project owner.
-- Never embed the service_role key in the Android application.

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  full_name text,
  role text not null default 'facility' check (role in ('admin','facility')),
  created_at timestamptz not null default now()
);

create table if not exists public.paint_master (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  code text,
  paint_type text not null check (paint_type in ('OIL BASE','WATER BASE')),
  unit text not null check (unit in ('Can','Pail')),
  opening_stock integer not null default 0 check (opening_stock >= 0),
  current_stock integer not null default 0 check (current_stock >= 0),
  minimum_stock integer not null default 2 check (minimum_stock >= 0),
  active boolean not null default true,
  updated_at timestamptz not null default now()
);

create table if not exists public.inventory_transactions (
  id uuid primary key default gen_random_uuid(),
  client_tx_id uuid not null unique,
  paint_id uuid not null references public.paint_master(id),
  paint_name text not null,
  paint_code text,
  transaction_type text not null check (transaction_type in ('IN','OUT')),
  quantity integer not null check (quantity > 0),
  transaction_at timestamptz not null,
  purpose text,
  supplier text,
  remarks text,
  status text not null check (status in ('posted','rejected')),
  rejection_reason text,
  created_by uuid not null references auth.users(id),
  created_by_email text not null,
  created_at timestamptz not null default now()
);

create index if not exists idx_paint_type_name on public.paint_master(paint_type, name);
create index if not exists idx_tx_created_at on public.inventory_transactions(created_at desc);
create index if not exists idx_tx_paint_id on public.inventory_transactions(paint_id);
create index if not exists idx_tx_created_by on public.inventory_transactions(created_by);

-- Automatically create a standard Facility profile for each newly registered account.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles(id, email, full_name, role)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name',''), 'facility')
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute procedure public.handle_new_user();

create or replace function public.is_inventory_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

alter table public.profiles enable row level security;
alter table public.paint_master enable row level security;
alter table public.inventory_transactions enable row level security;

drop policy if exists "profiles read own or admin" on public.profiles;
create policy "profiles read own or admin" on public.profiles for select to authenticated
using (id = auth.uid() or public.is_inventory_admin());
drop policy if exists "admin manage profiles" on public.profiles;
create policy "admin manage profiles" on public.profiles for update to authenticated
using (public.is_inventory_admin()) with check (public.is_inventory_admin());

drop policy if exists "authenticated read paints" on public.paint_master;
create policy "authenticated read paints" on public.paint_master for select to authenticated using (true);
drop policy if exists "admin insert paints" on public.paint_master;
create policy "admin insert paints" on public.paint_master for insert to authenticated with check (public.is_inventory_admin());
drop policy if exists "admin update paints" on public.paint_master;
create policy "admin update paints" on public.paint_master for update to authenticated using (public.is_inventory_admin()) with check (public.is_inventory_admin());

drop policy if exists "authenticated read transactions" on public.inventory_transactions;
create policy "authenticated read transactions" on public.inventory_transactions for select to authenticated using (true);
-- No direct INSERT/UPDATE/DELETE policies for transactions. All posting goes through RPC.

-- Atomic, idempotent posting function. Server locks the paint row before checking/updating stock.
create or replace function public.post_inventory_transaction(
  p_client_tx_id uuid,
  p_paint_id uuid,
  p_transaction_type text,
  p_quantity integer,
  p_transaction_at timestamptz,
  p_purpose text default null,
  p_supplier text default null,
  p_remarks text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_user uuid := auth.uid();
  v_email text;
  v_paint public.paint_master%rowtype;
  v_existing public.inventory_transactions%rowtype;
  v_status text;
  v_reason text;
  v_new_stock integer;
begin
  if v_user is null then raise exception 'Authentication required'; end if;
  if not exists(select 1 from public.profiles where id = v_user and role in ('admin','facility')) then
    raise exception 'User is not authorized';
  end if;
  if p_quantity is null or p_quantity <= 0 then raise exception 'Quantity must be greater than zero'; end if;
  if p_transaction_type not in ('IN','OUT') then raise exception 'Invalid transaction type'; end if;

  select * into v_existing from public.inventory_transactions where client_tx_id = p_client_tx_id;
  if found then
    return jsonb_build_object('status', v_existing.status, 'transaction_id', v_existing.id, 'idempotent', true,
      'current_stock', (select current_stock from public.paint_master where id = v_existing.paint_id));
  end if;

  select * into v_paint from public.paint_master where id = p_paint_id and active = true for update;
  if not found then raise exception 'Paint item not found or inactive'; end if;
  select email into v_email from auth.users where id = v_user;

  if p_transaction_type = 'OUT' and v_paint.current_stock < p_quantity then
    v_status := 'rejected';
    v_reason := 'Insufficient stock at server';
    v_new_stock := v_paint.current_stock;
  else
    v_status := 'posted';
    v_new_stock := case when p_transaction_type = 'IN'
      then v_paint.current_stock + p_quantity else v_paint.current_stock - p_quantity end;
    update public.paint_master set current_stock = v_new_stock, updated_at = now() where id = p_paint_id;
  end if;

  insert into public.inventory_transactions(
    client_tx_id, paint_id, paint_name, paint_code, transaction_type, quantity,
    transaction_at, purpose, supplier, remarks, status, rejection_reason, created_by, created_by_email
  ) values (
    p_client_tx_id, p_paint_id, v_paint.name, v_paint.code, p_transaction_type, p_quantity,
    coalesce(p_transaction_at, now()), p_purpose, p_supplier, p_remarks, v_status, v_reason, v_user, coalesce(v_email,'')
  );

  return jsonb_build_object('status', v_status, 'current_stock', v_new_stock, 'reason', v_reason, 'idempotent', false);
end;
$$;

revoke all on function public.post_inventory_transaction(uuid,uuid,text,integer,timestamptz,text,text,text) from public;
grant execute on function public.post_inventory_transaction(uuid,uuid,text,integer,timestamptz,text,text,text) to authenticated;
grant select on public.profiles, public.paint_master, public.inventory_transactions to authenticated;
grant update (full_name) on public.profiles to authenticated;
grant update (name, code, paint_type, unit, opening_stock, minimum_stock, active, updated_at) on public.paint_master to authenticated;
grant insert (name, code, paint_type, unit, opening_stock, current_stock, minimum_stock, active) on public.paint_master to authenticated;

-- Seed the 23 initial paint types. Run once. Minimum values are provisional suggestions;
-- adjust them in the admin screen after deployment. Opening stock date: 15 Dec 2026.
insert into public.paint_master(name, code, paint_type, unit, opening_stock, current_stock, minimum_stock) values
('Dark Grey Hempel','10270','OIL BASE','Can',16,16,3),
('Light Grey Hempel',null,'OIL BASE','Can',0,0,2),
('Jet Black Hempel','19990','OIL BASE','Can',3,3,2),
('Yellow Jeruk Hempel','21410','OIL BASE','Can',6,6,2),
('Yellow Lemon','20300','OIL BASE','Can',11,11,2),
('Dark Blue Hempel','3J010','OIL BASE','Can',2,2,2),
('White Hempel','10000','OIL BASE','Can',2,2,2),
('Thinner Hempel',null,'OIL BASE','Can',14,14,3),
('Green Hempel','40900','OIL BASE','Can',2,2,2),
('Pillarbox Red','50800','OIL BASE','Can',6,6,2),
('Hempalin Primer Brown',null,'OIL BASE','Can',4,4,2),
('Hempadur Primer Mid Grey',null,'OIL BASE','Can',4,4,2),
('Hempel Curing Transparent',null,'OIL BASE','Can',3,3,2),
('Silver Light Alu','19000','OIL BASE','Can',8,8,2),
('Jotun Gardex Grey',null,'OIL BASE','Can',4,4,2),
('Jotun Thinner',null,'OIL BASE','Can',6,6,2),
('Propan Polyfloor',null,'OIL BASE','Pail',3,3,2),
('Propan Hardener / Curing',null,'OIL BASE','Can',3,3,2),
('Dulux Dove (Exterior)',null,'WATER BASE','Pail',0,0,2),
('Dulux Lakestone (Interior)',null,'WATER BASE','Pail',1,1,2),
('Dulux White on White (Interior)',null,'WATER BASE','Pail',0,0,2),
('Aquaproof / Watershield Grey',null,'WATER BASE','Pail',7,7,2),
('Nippon Paint Woodstain',null,'WATER BASE','Can',1,1,2)
on conflict (name) do nothing;

-- After creating the first user in Supabase Auth, promote that account to admin:
-- update public.profiles set role = 'admin' where email = 'your-admin-email@company.com';
