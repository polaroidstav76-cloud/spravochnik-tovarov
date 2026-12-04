begin;

create schema if not exists print_private;
revoke all on schema print_private from public;
grant usage on schema print_private to authenticated;

create table if not exists public.print_reorders (
  id text primary key check (id ~ '^[a-f0-9]{32}$'),
  owner_id uuid not null,
  branch_id bigint not null references public.sales_branches(id),
  branch text not null,
  direction text not null check (direction in ('wideformat','dtf','workshop','business')),
  files jsonb not null,
  sides integer,
  quantity integer,
  state text not null default 'uploading' check (state in ('uploading','ready','cancelled')),
  created timestamptz not null default now()
);

alter table public.print_reorders enable row level security;
revoke all on public.print_reorders from anon, authenticated;
grant select on public.print_reorders to authenticated;
drop policy if exists print_reorders_read on public.print_reorders;
create policy print_reorders_read on public.print_reorders for select to authenticated
using (public.is_staff() and (owner_id = (select auth.uid()) or public.is_admin()));

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('print-reorders', 'print-reorders', false, 4194304, array['application/octet-stream'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists print_reorders_read_chunks on storage.objects;
create policy print_reorders_read_chunks on storage.objects for select to authenticated
using (bucket_id = 'print-reorders' and exists (
  select 1 from public.print_reorders o
  where split_part(name, '/', 1) = o.owner_id::text and split_part(name, '/', 2) = o.id
));

drop policy if exists print_reorders_insert_chunks on storage.objects;
create policy print_reorders_insert_chunks on storage.objects for insert to authenticated
with check (bucket_id = 'print-reorders' and exists (
  select 1
  from public.print_reorders o
  cross join lateral jsonb_array_elements(o.files) with ordinality as f(file, ordinal)
  where o.owner_id = (select auth.uid()) and o.state = 'uploading'
    and split_part(name, '/', 1) = o.owner_id::text and split_part(name, '/', 2) = o.id
    and split_part(name, '/', 3) = (f.ordinal - 1)::text
    and case when name ~ '^[^/]+/[^/]+/[0-9]{1,2}/(0|[1-9][0-9]{0,8})$'
      then split_part(name, '/', 4)::bigint % 4194304 = 0
        and split_part(name, '/', 4)::bigint < (f.file->>'size')::bigint
      else false end
));

create or replace function print_private.create_order(
  p_id text, p_branch_id bigint, p_direction text, p_files jsonb, p_sides integer, p_quantity integer
) returns text language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  branch_name text;
  file jsonb;
  prior public.print_reorders%rowtype;
begin
  if actor is null or not public.is_staff() then raise exception 'Требуется вход сотрудника'; end if;
  select b.name into branch_name from public.sales_branches b
    where b.id = p_branch_id and b.is_active is distinct from false
      and b.is_test is distinct from true and b.is_workshop is distinct from true;
  if branch_name is null then raise exception 'Выберите действующий филиал'; end if;
  if p_id is null or p_id !~ '^[a-f0-9]{32}$' or p_direction is null
    or p_direction not in ('wideformat','dtf','workshop','business')
    or jsonb_typeof(p_files) is distinct from 'array'
  then raise exception 'Проверьте данные заказа'; end if;
  if jsonb_array_length(p_files) not between 1 and 50 then raise exception 'Выберите от 1 до 50 файлов'; end if;
  if p_direction = 'business' and (p_sides is null or p_quantity is null or p_sides not in (1,2)
    or p_sides <> jsonb_array_length(p_files) or p_quantity not in (110,310,510,1010))
  then raise exception 'Проверьте стороны и тираж визиток'; end if;
  if p_direction <> 'business' and (p_sides is not null or p_quantity is not null)
  then raise exception 'Стороны и тираж применяются к визиткам'; end if;
  for file in select value from jsonb_array_elements(p_files) loop
    if coalesce(length(file->>'name'),0) not between 1 and 255
      or file->>'name' ~ '[/[:cntrl:]]' or strpos(file->>'name', chr(92)) > 0
      or coalesce(file->>'size','') !~ '^[1-9][0-9]{0,8}$'
      or coalesce(file->>'copies','') !~ '^[1-9][0-9]{0,4}$'
    then raise exception 'Недопустимые параметры файла'; end if;
    if (file->>'size')::bigint > (case when p_direction = 'business' then 10485760 else 524288000 end)
      or (file->>'copies')::integer > 10000
      or (p_direction = 'wideformat' and file->>'name' !~* '\.tiff?$')
      or (p_direction = 'dtf' and file->>'name' !~* '\.(png|psd|tiff?)$')
      or (p_direction = 'business' and file->>'name' !~* '\.jpe?g$')
    then raise exception 'Файл не подходит для выбранного направления'; end if;
  end loop;
  insert into public.print_reorders(id,owner_id,branch_id,branch,direction,files,sides,quantity)
    values (p_id,actor,p_branch_id,branch_name,p_direction,p_files,p_sides,p_quantity)
    on conflict (id) do nothing;
  select * into prior from public.print_reorders where id = p_id and owner_id = actor;
  if not found or prior.branch_id <> p_branch_id or prior.direction <> p_direction or prior.files <> p_files
    or prior.sides is distinct from p_sides or prior.quantity is distinct from p_quantity
  then raise exception 'Номер заказа уже используется'; end if;
  return prior.state;
end $$;

create or replace function print_private.change_order(
  p_id text, p_action text, p_index integer, p_copies integer
) returns void language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  order_row public.print_reorders%rowtype;
begin
  if actor is null or not public.is_staff() then raise exception 'Требуется вход сотрудника'; end if;
  select * into order_row from public.print_reorders where id = p_id
    and (owner_id = actor or public.is_admin()) for update;
  if not found then raise exception 'Заказ не найден'; end if;
  if p_action = 'cancel' then
    update public.print_reorders set state = 'cancelled' where id = p_id;
  elsif p_action = 'finish' and order_row.state = 'ready' then
    return;
  elsif p_action = 'finish' and order_row.state = 'uploading' then
    if exists (
      select 1 from jsonb_array_elements(order_row.files) with ordinality as f(file, ordinal)
      cross join lateral generate_series(0::bigint, (f.file->>'size')::bigint - 1, 4194304::bigint) as part(offset_bytes)
      left join storage.objects obj on obj.bucket_id = 'print-reorders'
        and obj.name = order_row.owner_id::text || '/' || p_id || '/' || (f.ordinal - 1)::text || '/' || part.offset_bytes::text
      where obj.metadata->>'size' is distinct from
        least(4194304::bigint, (f.file->>'size')::bigint - part.offset_bytes)::text
    ) then raise exception 'Дождитесь полной загрузки всех файлов'; end if;
    update public.print_reorders set state = 'ready' where id = p_id;
  elsif p_action = 'copies' and order_row.state = 'ready' and order_row.direction = 'dtf'
    and p_index between 0 and jsonb_array_length(order_row.files) - 1 and p_copies between 1 and 10000 then
    update public.print_reorders set files = jsonb_set(files,array[p_index::text,'copies'],to_jsonb(p_copies))
      where id = p_id;
  else
    raise exception 'Действие недоступно для этого заказа';
  end if;
end $$;

create or replace function public.create_print_reorder(
  p_id text, p_branch_id bigint, p_direction text, p_files jsonb, p_sides integer, p_quantity integer
) returns text language sql security invoker set search_path = '' as $$
  select print_private.create_order(p_id,p_branch_id,p_direction,p_files,p_sides,p_quantity)
$$;
create or replace function public.update_print_reorder(
  p_id text, p_action text, p_index integer, p_copies integer
) returns void language sql security invoker set search_path = '' as $$
  select print_private.change_order(p_id,p_action,p_index,p_copies)
$$;

revoke all on function print_private.create_order(text,bigint,text,jsonb,integer,integer),
  print_private.change_order(text,text,integer,integer), public.create_print_reorder(text,bigint,text,jsonb,integer,integer),
  public.update_print_reorder(text,text,integer,integer) from public, anon;
grant execute on function print_private.create_order(text,bigint,text,jsonb,integer,integer),
  print_private.change_order(text,text,integer,integer), public.create_print_reorder(text,bigint,text,jsonb,integer,integer),
  public.update_print_reorder(text,text,integer,integer) to authenticated;

commit;
