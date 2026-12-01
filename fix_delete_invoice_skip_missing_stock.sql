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
