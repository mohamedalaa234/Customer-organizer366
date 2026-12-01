-- StoreFlow Pro: ensure the single shop settings row exists and admin can save it.
-- Run in Supabase SQL Editor only if the app reports a settings permission/schema error.
insert into public.sf_settings (id, store_name)
values (1, 'STORE FLOW')
on conflict (id) do nothing;

alter table public.sf_settings enable row level security;
drop policy if exists sf_settings_read on public.sf_settings;
create policy sf_settings_read on public.sf_settings
  for select to authenticated using (true);
drop policy if exists sf_settings_admin on public.sf_settings;
create policy sf_settings_admin on public.sf_settings
  for all to authenticated
  using (public.sf_is_admin())
  with check (public.sf_is_admin());
grant select, insert, update on public.sf_settings to authenticated;
