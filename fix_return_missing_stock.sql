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
