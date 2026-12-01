-- StoreFlow Pro: soft-delete catalog products so historical invoices remain intact.
-- Run once in Supabase SQL Editor before using the updated app.js.
alter table public.sf_products
  add column if not exists is_deleted boolean not null default false;

-- Keep all existing products visible unless explicitly archived.
update public.sf_products set is_deleted = false where is_deleted is null;

-- Do not delete sf_variants or sf_sale_items. Invoice lines keep their original
-- variant relation and snapshots; the app hides archived products from stock/sales.
