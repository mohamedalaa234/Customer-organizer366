-- StoreFlow Pro: preserve product details on invoice lines and backfill old invoices.
-- Run this in Supabase SQL Editor. It does not delete or modify invoice totals.

alter table public.sf_sale_items add column if not exists product_name text;
alter table public.sf_sale_items add column if not exists category_snapshot text;
alter table public.sf_sale_items add column if not exists color_snapshot text;
alter table public.sf_sale_items add column if not exists size_snapshot text;
alter table public.sf_sale_items add column if not exists barcode_snapshot text;
alter table public.sf_sale_items add column if not exists sku_snapshot text;

-- Recover names/details for historical invoice lines that still reference a variant.
update public.sf_sale_items si
set product_name = coalesce(nullif(trim(si.product_name), ''), p.name),
    category_snapshot = coalesce(si.category_snapshot, p.category),
    color_snapshot = coalesce(si.color_snapshot, v.color),
    size_snapshot = coalesce(si.size_snapshot, v.size),
    barcode_snapshot = coalesce(si.barcode_snapshot, v.barcode),
    sku_snapshot = coalesce(si.sku_snapshot, v.sku)
from public.sf_variants v
join public.sf_products p on p.id = v.product_id
where si.variant_id = v.id
  and (si.product_name is null or trim(si.product_name) = ''
       or si.color_snapshot is null or si.size_snapshot is null
       or si.barcode_snapshot is null or si.sku_snapshot is null);

-- Automatically snapshot product and variant details whenever a sale line is inserted.
create or replace function public.sf_snapshot_sale_item_product()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_variant public.sf_variants%rowtype;
  v_product public.sf_products%rowtype;
begin
  if new.variant_id is not null then
    select * into v_variant from public.sf_variants where id = new.variant_id;
    if found then
      select * into v_product from public.sf_products where id = v_variant.product_id;
      if found then
        new.product_name := coalesce(nullif(trim(new.product_name), ''), v_product.name);
        new.category_snapshot := coalesce(new.category_snapshot, v_product.category);
      end if;
      new.color_snapshot := coalesce(new.color_snapshot, v_variant.color);
      new.size_snapshot := coalesce(new.size_snapshot, v_variant.size);
      new.barcode_snapshot := coalesce(new.barcode_snapshot, v_variant.barcode);
      new.sku_snapshot := coalesce(new.sku_snapshot, v_variant.sku);
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_sf_snapshot_sale_item_product on public.sf_sale_items;
create trigger trg_sf_snapshot_sale_item_product
before insert or update of variant_id on public.sf_sale_items
for each row execute function public.sf_snapshot_sale_item_product();
