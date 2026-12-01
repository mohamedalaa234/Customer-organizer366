-- StoreFlow Pro additive migration. Run once in Supabase SQL Editor.
-- This script does not drop tables or delete existing business data.

-- Allow manager-created staff roles and retain existing profiles.
alter table public.sf_profiles drop constraint if exists sf_profiles_role_check;
alter table public.sf_profiles add constraint sf_profiles_role_check
  check (role in ('admin','cashier','stock'));

-- Store logo is stored as a compressed data URL by the browser.
alter table public.sf_settings add column if not exists logo_data text;

-- Customer directory. Historical sale.customer_name remains a snapshot,
-- so deleting a customer never deletes or rewrites old invoices.
create table if not exists public.sf_customers (
  id uuid primary key default gen_random_uuid(),
  full_name text not null,
  phone text,
  notes text,
  created_at timestamptz not null default now()
);
alter table public.sf_customers enable row level security;
drop policy if exists sf_customers_admin on public.sf_customers;
create policy sf_customers_admin on public.sf_customers
  for all to authenticated using (public.sf_is_admin())
  with check (public.sf_is_admin());
grant select, insert, update, delete on public.sf_customers to authenticated;

-- A manager-only transactional delete. The invoice's sold quantities are
-- returned before deletion; if any step fails, the whole transaction rolls back.
create or replace function public.sf_delete_sale_restore_stock(p_sale_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item record;
  v_sale public.sf_sales%rowtype;
begin
  if auth.uid() is null or not public.sf_is_admin() then
    raise exception 'هذه العملية متاحة للمدير فقط';
  end if;
  select * into v_sale from public.sf_sales where id = p_sale_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  for v_item in
    select variant_id, sum(quantity)::integer as quantity
    from public.sf_sale_items where sale_id = p_sale_id
    group by variant_id
  loop
    update public.sf_variants
       set stock = stock + v_item.quantity
     where id = v_item.variant_id;
    if not found then
      raise exception 'تعذر إرجاع مخزون أحد الأصناف؛ لم يتم حذف الفاتورة';
    end if;
  end loop;
  delete from public.sf_sales where id = p_sale_id;
end;
$$;
revoke all on function public.sf_delete_sale_restore_stock(uuid) from public;
grant execute on function public.sf_delete_sale_restore_stock(uuid) to authenticated;

-- Save the manually entered seller name on each invoice while keeping the
-- authenticated account as cashier_id for audit/history.
create or replace function public.sf_create_sale(
  p_customer_name text,
  p_subtotal numeric,
  p_discount numeric,
  p_items jsonb,
  p_seller_name text default null
) returns uuid
language plpgsql security definer set search_path=public as $$
declare
  v_sale uuid;
  v_item jsonb;
  v_variant public.sf_variants%rowtype;
  v_qty integer;
  v_price numeric;
  v_seller text;
begin
  if auth.uid() is null then raise exception 'يجب تسجيل الدخول'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 then raise exception 'الفاتورة فارغة'; end if;
  select coalesce(nullif(trim(p_seller_name),''), nullif(trim(full_name),''),
    case when role='admin' then 'المدير' else 'موظف' end)
    into v_seller from public.sf_profiles where id=auth.uid();
  if v_seller is null then v_seller := 'المدير'; end if;
  insert into public.sf_sales(customer_name,subtotal,discount,total,cashier_id,cashier_name)
  values(nullif(p_customer_name,''),p_subtotal,p_discount,p_subtotal-p_discount,auth.uid(),v_seller)
  returning id into v_sale;
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'quantity')::integer;
    v_price := (v_item->>'price')::numeric;
    select * into v_variant from public.sf_variants where id=(v_item->>'variant_id')::uuid for update;
    if not found then raise exception 'الصنف غير موجود'; end if;
    if v_qty<=0 or v_variant.stock<v_qty then raise exception 'الكمية غير كافية للصنف: %',v_variant.barcode; end if;
    update public.sf_variants set stock=stock-v_qty where id=v_variant.id;
    insert into public.sf_sale_items(sale_id,variant_id,quantity,price,cost)
    values(v_sale,v_variant.id,v_qty,v_price,v_variant.cost);
  end loop;
  return v_sale;
end; $$;
revoke all on function public.sf_create_sale(text,numeric,numeric,jsonb,text) from public;
grant execute on function public.sf_create_sale(text,numeric,numeric,jsonb,text) to authenticated;

-- Allow return movements in the stock ledger.
alter table public.sf_stock_movements drop constraint if exists sf_stock_movements_movement_type_check;
alter table public.sf_stock_movements add constraint sf_stock_movements_movement_type_check
  check (movement_type in ('receive','adjust','return'));

-- Sales returns: supports partial and full item returns, restores stock atomically,
-- and prevents returning more than the original sold quantity.
create table if not exists public.sf_returns (
  id uuid primary key default gen_random_uuid(),
  return_no text not null unique default ('RT-'||to_char(now(),'YYMMDD')||'-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,6))),
  sale_id uuid not null references public.sf_sales(id),
  reason text,
  total numeric(12,2) not null default 0,
  created_by uuid references public.sf_profiles(id),
  created_at timestamptz not null default now()
);
create table if not exists public.sf_return_items (
  id uuid primary key default gen_random_uuid(),
  return_id uuid not null references public.sf_returns(id) on delete cascade,
  sale_item_id uuid not null references public.sf_sale_items(id),
  variant_id uuid not null references public.sf_variants(id),
  quantity integer not null check(quantity>0),
  price numeric(12,2) not null check(price>=0)
);
alter table public.sf_returns enable row level security;
alter table public.sf_return_items enable row level security;
drop policy if exists sf_returns_read on public.sf_returns;
create policy sf_returns_read on public.sf_returns for select to authenticated using (public.sf_is_admin() or exists(select 1 from public.sf_sales s where s.id=sale_id and s.cashier_id=auth.uid()));
drop policy if exists sf_return_items_read on public.sf_return_items;
create policy sf_return_items_read on public.sf_return_items for select to authenticated using (exists(select 1 from public.sf_returns r join public.sf_sales s on s.id=r.sale_id where r.id=return_id and (public.sf_is_admin() or s.cashier_id=auth.uid())));
grant select on public.sf_returns,public.sf_return_items to authenticated;
create or replace function public.sf_create_return(p_sale_id uuid,p_items jsonb,p_reason text default null)
returns text language plpgsql security definer set search_path=public as $$
declare
  v_return uuid;
  v_return_no text;
  v_item jsonb;
  v_sale_item public.sf_sale_items%rowtype;
  v_variant public.sf_variants%rowtype;
  v_qty integer;
  v_total numeric(12,2):=0;
  v_returned integer;
begin
  if auth.uid() is null then raise exception 'يجب تسجيل الدخول'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'لم يتم تحديد أصناف للمرتجع'; end if;
  if not (public.sf_is_admin() or exists(select 1 from public.sf_sales where id=p_sale_id and cashier_id=auth.uid())) then
    raise exception 'ليس لديك صلاحية لإجراء مرتجع لهذه الفاتورة';
  end if;
  perform 1 from public.sf_sales where id=p_sale_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  insert into public.sf_returns(sale_id,reason,total,created_by) values(p_sale_id,nullif(trim(p_reason),''),0,auth.uid()) returning id,return_no into v_return,v_return_no;
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty:=(v_item->>'quantity')::integer;
    if v_qty<=0 then raise exception 'كمية المرتجع غير صحيحة'; end if;
    select * into v_sale_item from public.sf_sale_items where id=(v_item->>'sale_item_id')::uuid and sale_id=p_sale_id for update;
    if not found then raise exception 'الصنف لا ينتمي إلى هذه الفاتورة'; end if;
    select coalesce(sum(ri.quantity),0)::integer into v_returned from public.sf_return_items ri join public.sf_returns r on r.id=ri.return_id where ri.sale_item_id=v_sale_item.id;
    if v_returned+v_qty>v_sale_item.quantity then raise exception 'كمية المرتجع أكبر من الكمية المباعة للصنف'; end if;
    select * into v_variant from public.sf_variants where id=v_sale_item.variant_id for update;
    if not found then raise exception 'الصنف غير موجود بالمخزون'; end if;
    insert into public.sf_return_items(return_id,sale_item_id,variant_id,quantity,price) values(v_return,v_sale_item.id,v_variant.id,v_qty,v_sale_item.price);
    update public.sf_variants set stock=stock+v_qty where id=v_variant.id;
    insert into public.sf_stock_movements(product_id,variant_id,movement_type,quantity,note,created_by)
    values(v_variant.product_id,v_variant.id,'return',v_qty,'مرتجع من فاتورة '||p_sale_id::text,auth.uid());
    v_total:=v_total+(v_qty*v_sale_item.price);
  end loop;
  update public.sf_returns set total=v_total where id=v_return;
  return v_return_no;
end; $$;
revoke all on function public.sf_create_return(uuid,jsonb,text) from public;
grant execute on function public.sf_create_return(uuid,jsonb,text) to authenticated;

-- Bulk deletion helpers. These are manager-only and transactional.
-- Deleting a sale restores only the quantity not already restored by returns.
create or replace function public.sf_delete_sale_restore_stock(p_sale_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare
  v_item record;
  v_sale public.sf_sales%rowtype;
  v_net integer;
begin
  if auth.uid() is null or not public.sf_is_admin() then
    raise exception 'هذه العملية متاحة للمدير فقط';
  end if;
  select * into v_sale from public.sf_sales where id=p_sale_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  for v_item in
    select si.variant_id, si.id as sale_item_id, si.quantity,
      coalesce((select sum(ri.quantity) from public.sf_return_items ri join public.sf_returns r on r.id=ri.return_id where r.sale_id=p_sale_id and ri.sale_item_id=si.id),0)::integer as returned_qty
    from public.sf_sale_items si where si.sale_id=p_sale_id
  loop
    v_net := greatest(0, v_item.quantity-v_item.returned_qty);
    if v_net>0 then
      update public.sf_variants set stock=stock+v_net where id=v_item.variant_id;
      if not found then raise exception 'تعذر إرجاع مخزون أحد الأصناف؛ لم يتم حذف الفاتورة'; end if;
      insert into public.sf_stock_movements(product_id,variant_id,movement_type,quantity,note,created_by)
      select product_id,id,'adjust',v_net,'استعادة مخزون بعد حذف الفاتورة '||v_sale.invoice_no,auth.uid()
      from public.sf_variants where id=v_item.variant_id;
    end if;
  end loop;
  delete from public.sf_returns where sale_id=p_sale_id;
  delete from public.sf_sales where id=p_sale_id;
end; $$;
revoke all on function public.sf_delete_sale_restore_stock(uuid) from public;
grant execute on function public.sf_delete_sale_restore_stock(uuid) to authenticated;

create or replace function public.sf_clear_sales_restore_stock()
returns integer language plpgsql security definer set search_path=public as $$
declare v_sale record; v_count integer:=0;
begin
  if auth.uid() is null or not public.sf_is_admin() then raise exception 'هذه العملية متاحة للمدير فقط'; end if;
  for v_sale in select id from public.sf_sales order by created_at for update loop
    perform public.sf_delete_sale_restore_stock(v_sale.id);
    v_count:=v_count+1;
  end loop;
  return v_count;
end; $$;
revoke all on function public.sf_clear_sales_restore_stock() from public;
grant execute on function public.sf_clear_sales_restore_stock() to authenticated;

create or replace function public.sf_clear_returns_history()
returns integer language plpgsql security definer set search_path=public as $$
declare v_count integer;
begin
  if auth.uid() is null or not public.sf_is_admin() then raise exception 'هذه العملية متاحة للمدير فقط'; end if;
  select count(*) into v_count from public.sf_returns;
  delete from public.sf_returns;
  return v_count;
end; $$;
revoke all on function public.sf_clear_returns_history() from public;
grant execute on function public.sf_clear_returns_history() to authenticated;

-- Preserve invoice item details when a catalog product/variant is deleted.
alter table public.sf_sale_items add column if not exists product_name text;
alter table public.sf_sale_items add column if not exists category_snapshot text;
alter table public.sf_sale_items add column if not exists color_snapshot text;
alter table public.sf_sale_items add column if not exists size_snapshot text;
alter table public.sf_sale_items add column if not exists barcode_snapshot text;
alter table public.sf_sale_items add column if not exists sku_snapshot text;
update public.sf_sale_items si
set product_name=coalesce(si.product_name,p.name),
    category_snapshot=coalesce(si.category_snapshot,p.category),
    color_snapshot=coalesce(si.color_snapshot,v.color),
    size_snapshot=coalesce(si.size_snapshot,v.size),
    barcode_snapshot=coalesce(si.barcode_snapshot,v.barcode),
    sku_snapshot=coalesce(si.sku_snapshot,v.sku)
from public.sf_variants v join public.sf_products p on p.id=v.product_id
where si.variant_id=v.id;

-- Deleting a variant keeps the invoice line but detaches its live stock reference.
alter table public.sf_sale_items alter column variant_id drop not null;
alter table public.sf_sale_items drop constraint if exists sf_sale_items_variant_id_fkey;
alter table public.sf_sale_items add constraint sf_sale_items_variant_id_fkey
  foreign key (variant_id) references public.sf_variants(id) on delete set null;

-- Return history also remains attached to the invoice line after catalog deletion.
alter table public.sf_return_items alter column variant_id drop not null;
alter table public.sf_return_items drop constraint if exists sf_return_items_variant_id_fkey;
alter table public.sf_return_items add constraint sf_return_items_variant_id_fkey
  foreign key (variant_id) references public.sf_variants(id) on delete set null;

-- New sales store a permanent snapshot of the product information on each invoice line.
create or replace function public.sf_create_sale(
  p_customer_name text,
  p_subtotal numeric,
  p_discount numeric,
  p_items jsonb,
  p_seller_name text default null
) returns uuid
language plpgsql security definer set search_path=public as $$
declare
  v_sale uuid;
  v_item jsonb;
  v_variant public.sf_variants%rowtype;
  v_product public.sf_products%rowtype;
  v_qty integer;
  v_price numeric;
  v_seller text;
begin
  if auth.uid() is null then raise exception 'يجب تسجيل الدخول'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 then raise exception 'الفاتورة فارغة'; end if;
  select coalesce(nullif(trim(p_seller_name),''), nullif(trim(full_name),''),
    case when role='admin' then 'المدير' else 'موظف' end)
    into v_seller from public.sf_profiles where id=auth.uid();
  if v_seller is null then v_seller := 'المدير'; end if;
  insert into public.sf_sales(customer_name,subtotal,discount,total,cashier_id,cashier_name)
  values(nullif(p_customer_name,''),p_subtotal,p_discount,p_subtotal-p_discount,auth.uid(),v_seller)
  returning id into v_sale;
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'quantity')::integer;
    v_price := (v_item->>'price')::numeric;
    select * into v_variant from public.sf_variants where id=(v_item->>'variant_id')::uuid for update;
    if not found then raise exception 'الصنف غير موجود'; end if;
    select * into v_product from public.sf_products where id=v_variant.product_id;
    if v_qty<=0 or v_variant.stock<v_qty then raise exception 'الكمية غير كافية للصنف: %',v_variant.barcode; end if;
    update public.sf_variants set stock=stock-v_qty where id=v_variant.id;
    insert into public.sf_sale_items(sale_id,variant_id,quantity,price,cost,product_name,category_snapshot,color_snapshot,size_snapshot,barcode_snapshot,sku_snapshot)
    values(v_sale,v_variant.id,v_qty,v_price,v_variant.cost,v_product.name,v_product.category,v_variant.color,v_variant.size,v_variant.barcode,v_variant.sku);
  end loop;
  return v_sale;
end; $$;
revoke all on function public.sf_create_sale(text,numeric,numeric,jsonb,text) from public;
grant execute on function public.sf_create_sale(text,numeric,numeric,jsonb,text) to authenticated;

-- If a previously sold product was deleted, deleting its invoice must not fail
-- while attempting to restore stock to a catalog item that no longer exists.
create or replace function public.sf_delete_sale_restore_stock(p_sale_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare
  v_item record;
  v_sale public.sf_sales%rowtype;
  v_net integer;
begin
  if auth.uid() is null or not public.sf_is_admin() then raise exception 'هذه العملية متاحة للمدير فقط'; end if;
  select * into v_sale from public.sf_sales where id=p_sale_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  for v_item in
    select si.variant_id, si.id as sale_item_id, si.quantity,
      coalesce((select sum(ri.quantity) from public.sf_return_items ri join public.sf_returns r on r.id=ri.return_id where r.sale_id=p_sale_id and ri.sale_item_id=si.id),0)::integer as returned_qty
    from public.sf_sale_items si where si.sale_id=p_sale_id
  loop
    v_net := greatest(0, v_item.quantity-v_item.returned_qty);
    if v_net>0 and v_item.variant_id is not null then
      update public.sf_variants set stock=stock+v_net where id=v_item.variant_id;
      if not found then raise exception 'تعذر إرجاع مخزون أحد الأصناف؛ لم يتم حذف الفاتورة'; end if;
      insert into public.sf_stock_movements(product_id,variant_id,movement_type,quantity,note,created_by)
      select product_id,id,'adjust',v_net,'استعادة مخزون بعد حذف الفاتورة '||v_sale.invoice_no,auth.uid()
      from public.sf_variants where id=v_item.variant_id;
    end if;
  end loop;
  delete from public.sf_returns where sale_id=p_sale_id;
  delete from public.sf_sales where id=p_sale_id;
end; $$;
revoke all on function public.sf_delete_sale_restore_stock(uuid) from public;
grant execute on function public.sf_delete_sale_restore_stock(uuid) to authenticated;

-- Re-apply the invoice-preserving FK fix at the end of the migration as well.
-- This standalone block is also provided as fix_product_delete_foreign_key.sql.
alter table public.sf_sale_items add column if not exists product_name text;
alter table public.sf_sale_items add column if not exists category_snapshot text;
alter table public.sf_sale_items add column if not exists color_snapshot text;
alter table public.sf_sale_items add column if not exists size_snapshot text;
alter table public.sf_sale_items add column if not exists barcode_snapshot text;
alter table public.sf_sale_items add column if not exists sku_snapshot text;
update public.sf_sale_items si
set product_name = coalesce(si.product_name, p.name),
    category_snapshot = coalesce(si.category_snapshot, p.category),
    color_snapshot = coalesce(si.color_snapshot, v.color),
    size_snapshot = coalesce(si.size_snapshot, v.size),
    barcode_snapshot = coalesce(si.barcode_snapshot, v.barcode),
    sku_snapshot = coalesce(si.sku_snapshot, v.sku)
from public.sf_variants v
join public.sf_products p on p.id = v.product_id
where si.variant_id = v.id;

alter table public.sf_sale_items alter column variant_id drop not null;
alter table public.sf_sale_items drop constraint if exists sf_sale_items_variant_id_fkey;
alter table public.sf_sale_items add constraint sf_sale_items_variant_id_fkey
  foreign key (variant_id) references public.sf_variants(id) on delete set null;

alter table public.sf_return_items alter column variant_id drop not null;
alter table public.sf_return_items drop constraint if exists sf_return_items_variant_id_fkey;
alter table public.sf_return_items add constraint sf_return_items_variant_id_fkey
  foreign key (variant_id) references public.sf_variants(id) on delete set null;

-- StoreFlow Pro: allow returns even when the sold product/variant was deleted.
-- A missing catalog item is recreated from the historical invoice snapshot,
-- and its stock starts at the returned quantity. Existing items are incremented.

alter table public.sf_sale_items add column if not exists product_name text;
alter table public.sf_sale_items add column if not exists category_snapshot text;
alter table public.sf_sale_items add column if not exists color_snapshot text;
alter table public.sf_sale_items add column if not exists size_snapshot text;
alter table public.sf_sale_items add column if not exists barcode_snapshot text;
alter table public.sf_sale_items add column if not exists sku_snapshot text;

alter table public.sf_return_items alter column variant_id drop not null;
alter table public.sf_return_items drop constraint if exists sf_return_items_variant_id_fkey;
alter table public.sf_return_items add constraint sf_return_items_variant_id_fkey
  foreign key (variant_id) references public.sf_variants(id) on delete set null;

create or replace function public.sf_create_return(p_sale_id uuid,p_items jsonb,p_reason text default null)
returns text
language plpgsql
security definer
set search_path=public
as $$
declare
  v_return uuid;
  v_return_no text;
  v_item jsonb;
  v_sale_item public.sf_sale_items%rowtype;
  v_variant public.sf_variants%rowtype;
  v_product_id uuid;
  v_qty integer;
  v_total numeric(12,2):=0;
  v_returned integer;
  v_barcode text;
begin
  if auth.uid() is null then raise exception 'يجب تسجيل الدخول'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'لم يتم تحديد أصناف للمرتجع'; end if;
  if not (public.sf_is_admin() or exists(select 1 from public.sf_sales where id=p_sale_id and cashier_id=auth.uid())) then
    raise exception 'ليس لديك صلاحية لإجراء مرتجع لهذه الفاتورة';
  end if;
  perform 1 from public.sf_sales where id=p_sale_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;

  insert into public.sf_returns(sale_id,reason,total,created_by)
  values(p_sale_id,nullif(trim(p_reason),''),0,auth.uid())
  returning id,return_no into v_return,v_return_no;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty:=(v_item->>'quantity')::integer;
    if v_qty<=0 then raise exception 'كمية المرتجع غير صحيحة'; end if;
    select * into v_sale_item
      from public.sf_sale_items
      where id=(v_item->>'sale_item_id')::uuid and sale_id=p_sale_id
      for update;
    if not found then raise exception 'الصنف لا ينتمي إلى هذه الفاتورة'; end if;

    select coalesce(sum(ri.quantity),0)::integer into v_returned
      from public.sf_return_items ri
      join public.sf_returns r on r.id=ri.return_id
      where ri.sale_item_id=v_sale_item.id;
    if v_returned+v_qty>v_sale_item.quantity then
      raise exception 'كمية المرتجع أكبر من الكمية المباعة للصنف';
    end if;

    v_product_id:=null;
    v_variant:=null;
    if v_sale_item.variant_id is not null then
      select * into v_variant from public.sf_variants where id=v_sale_item.variant_id for update;
      if found then
        v_product_id:=v_variant.product_id;
        update public.sf_variants set stock=stock+v_qty where id=v_variant.id;
      end if;
    end if;

    -- If the variant/product was deleted, rebuild a stock item from the invoice snapshot.
    if v_product_id is null then
      select id into v_product_id
        from public.sf_products
        where name=coalesce(nullif(trim(v_sale_item.product_name),''),'صنف مرتجع')
          and category is not distinct from v_sale_item.category_snapshot
          and sku is not distinct from v_sale_item.sku_snapshot
        order by created_at desc limit 1;
      if v_product_id is null then
        insert into public.sf_products(name,category,sku)
        values(coalesce(nullif(trim(v_sale_item.product_name),''),'صنف مرتجع'),v_sale_item.category_snapshot,v_sale_item.sku_snapshot)
        returning id into v_product_id;
      end if;

      v_barcode:=nullif(trim(v_sale_item.barcode_snapshot),'');
      if v_barcode is null or exists(select 1 from public.sf_variants where barcode=v_barcode) then
        v_barcode:='RET-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
      end if;

      insert into public.sf_variants(product_id,color,size,barcode,sku,stock,cost,price)
      values(v_product_id,v_sale_item.color_snapshot,v_sale_item.size_snapshot,v_barcode,
             v_sale_item.sku_snapshot,v_qty,coalesce(v_sale_item.cost,0),v_sale_item.price)
      returning * into v_variant;
    end if;

    insert into public.sf_return_items(return_id,sale_item_id,variant_id,quantity,price)
    values(v_return,v_sale_item.id,v_variant.id,v_qty,v_sale_item.price);

    insert into public.sf_stock_movements(product_id,variant_id,movement_type,quantity,note,created_by)
    values(v_product_id,v_variant.id,'return',v_qty,'مرتجع من فاتورة '||p_sale_id::text,auth.uid());

    v_total:=v_total+(v_qty*v_sale_item.price);
  end loop;

  update public.sf_returns set total=v_total where id=v_return;
  return v_return_no;
end;
$$;

revoke all on function public.sf_create_return(uuid,jsonb,text) from public;
grant execute on function public.sf_create_return(uuid,jsonb,text) to authenticated;


-- StoreFlow Pro: allow deleting an invoice even when one or more sold variants
-- have already been deleted. Restore quantities only for variants that still exist.
-- Historical invoice/return records are removed with the invoice as before.

create or replace function public.sf_delete_sale_restore_stock(p_sale_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item record;
  v_sale public.sf_sales%rowtype;
  v_net integer;
  v_product_id uuid;
begin
  if auth.uid() is null or not public.sf_is_admin() then
    raise exception 'هذه العملية متاحة للمدير فقط';
  end if;

  select * into v_sale
  from public.sf_sales
  where id = p_sale_id
  for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;

  for v_item in
    select si.variant_id, si.id as sale_item_id, si.quantity,
      coalesce((
        select sum(ri.quantity)
        from public.sf_return_items ri
        join public.sf_returns r on r.id = ri.return_id
        where r.sale_id = p_sale_id and ri.sale_item_id = si.id
      ), 0)::integer as returned_qty
    from public.sf_sale_items si
    where si.sale_id = p_sale_id
  loop
    -- Only the net quantity still out of stock is restored.
    v_net := greatest(0, v_item.quantity - v_item.returned_qty);

    -- If the original variant was deleted, variant_id should normally be NULL
    -- through ON DELETE SET NULL. If it is NULL/stale, skip restoration and
    -- continue deleting the invoice instead of aborting the transaction.
    if v_net > 0 and v_item.variant_id is not null then
      update public.sf_variants
         set stock = stock + v_net
       where id = v_item.variant_id
       returning product_id into v_product_id;

      if found then
        insert into public.sf_stock_movements(
          product_id, variant_id, movement_type, quantity, note, created_by
        ) values (
          v_product_id, v_item.variant_id, 'adjust', v_net,
          'استعادة مخزون بعد حذف الفاتورة ' || v_sale.invoice_no, auth.uid()
        );
      end if;
    end if;
  end loop;

  delete from public.sf_returns where sale_id = p_sale_id;
  delete from public.sf_sales where id = p_sale_id;
end;
$$;

revoke all on function public.sf_delete_sale_restore_stock(uuid) from public;
grant execute on function public.sf_delete_sale_restore_stock(uuid) to authenticated;
