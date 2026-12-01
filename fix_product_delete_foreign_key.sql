-- StoreFlow Pro: allow deleting catalog products while keeping historical invoice lines.
-- Run this script in Supabase SQL Editor, then retry deleting the product.

-- Ensure the historical invoice snapshot columns exist before using them.
-- This is safe to run even if some/all columns were already added by migration.sql.
alter table public.sf_sale_items add column if not exists product_name text;
alter table public.sf_sale_items add column if not exists category_snapshot text;
alter table public.sf_sale_items add column if not exists color_snapshot text;
alter table public.sf_sale_items add column if not exists size_snapshot text;
alter table public.sf_sale_items add column if not exists barcode_snapshot text;
alter table public.sf_sale_items add column if not exists sku_snapshot text;

-- Backfill the snapshot from the current catalog before detaching invoice lines.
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

-- A deleted variant should detach from the invoice line, not delete the invoice line.
alter table public.sf_sale_items
  alter column variant_id drop not null;

alter table public.sf_sale_items
  drop constraint if exists sf_sale_items_variant_id_fkey;

alter table public.sf_sale_items
  add constraint sf_sale_items_variant_id_fkey
  foreign key (variant_id)
  references public.sf_variants(id)
  on delete set null;

-- Keep return history linked to the original invoice line. Its catalog variant
-- reference becomes NULL when the product is removed from the catalog.
alter table public.sf_return_items
  alter column variant_id drop not null;

alter table public.sf_return_items
  drop constraint if exists sf_return_items_variant_id_fkey;

alter table public.sf_return_items
  add constraint sf_return_items_variant_id_fkey
  foreign key (variant_id)
  references public.sf_variants(id)
  on delete set null;
