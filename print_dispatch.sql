begin;

create table public.print_dispatch_settings (
  direction text primary key check (direction in ('wideformat','workshop')),
  recipient text not null check (recipient ~ '^[^[:space:]@<>]+@[^[:space:]@<>]+\.[^[:space:]@<>]+$'),
  days smallint[] not null default '{}' check (days <@ array[1,2,3,4,5,6,7]::smallint[]),
  hours time[] not null default '{}' check (cardinality(hours) <= 8),
  enabled boolean not null default false,
  changed_at timestamptz not null default now()
);
alter table public.print_dispatch_settings enable row level security;
revoke all on public.print_dispatch_settings from anon, authenticated;
grant select, insert, update on public.print_dispatch_settings to authenticated;
create policy print_dispatch_admin on public.print_dispatch_settings for all to authenticated
using ((select public.is_admin())) with check ((select public.is_admin()));

create table public.print_dispatch_jobs (
  order_id text primary key references public.print_reorders(id),
  recipient text not null,
  state text not null default 'waiting' check (state in ('waiting','working','sending','sent','uncertain','failed')),
  attempts integer not null default 0,
  next_at timestamptz not null default now(),
  lease uuid,
  lease_until timestamptz,
  problem text
);
alter table public.print_dispatch_jobs enable row level security;
revoke all on public.print_dispatch_jobs from anon, authenticated;
grant select on public.print_dispatch_jobs to authenticated;
grant select, insert, update on public.print_dispatch_jobs to service_role;
grant select on public.print_dispatch_settings, public.print_reorders to service_role;
create policy print_dispatch_status on public.print_dispatch_jobs for select to authenticated
using (exists (select 1 from public.print_reorders o where o.id = order_id));
create index print_dispatch_work_idx on public.print_dispatch_jobs(next_at,order_id) where state in ('waiting','working');
create index print_dispatch_ready_idx on public.print_reorders(direction,created) where state = 'ready';

create function print_private.queue_order(p_order text) returns void
language plpgsql security definer set search_path = '' as $$
declare address text;
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'Требуется доступ администратора'; end if;
  select s.recipient into address from public.print_reorders o
    join public.print_dispatch_settings s on s.direction = o.direction
    where o.id = p_order and o.state = 'ready';
  if address is null then raise exception 'Заказ не готов или получатель не настроен'; end if;
  insert into public.print_dispatch_jobs(order_id,recipient) values (p_order,address) on conflict do nothing;
end $$;
create function public.queue_print_dispatch(p_order text) returns void
language sql security invoker set search_path = '' as $$
  select print_private.queue_order(p_order)
$$;
revoke all on function print_private.queue_order(text), public.queue_print_dispatch(text) from public, anon;
grant execute on function print_private.queue_order(text), public.queue_print_dispatch(text) to authenticated;

create function public.claim_print_dispatch() returns jsonb
language plpgsql security invoker set search_path = '' as $$
declare
  picked public.print_dispatch_jobs%rowtype;
  order_data jsonb;
  current_msk timestamp := now() at time zone 'Europe/Moscow';
begin
  update public.print_dispatch_jobs set state = 'uncertain', problem = 'Нет подтверждения результата SMTP'
    where state = 'sending' and lease_until < now();
  insert into public.print_dispatch_jobs(order_id,recipient)
    select o.id,s.recipient from public.print_reorders o
      join public.print_dispatch_settings s on s.direction = o.direction
    where o.state = 'ready' and s.enabled and exists (
      select 1 from generate_series(0,7) as day_offset(n)
      cross join unnest(s.hours) as slot(t)
      where extract(isodow from current_msk::date - day_offset.n) = any(s.days)
        and (current_msk::date - day_offset.n) + slot.t <= current_msk
        and (((current_msk::date - day_offset.n) + slot.t) at time zone 'Europe/Moscow')
          >= greatest(o.created,s.changed_at)
    ) on conflict do nothing;
  select j.* into picked from public.print_dispatch_jobs j
    join public.print_reorders o on o.id = j.order_id and o.state = 'ready'
    where j.next_at <= now() and (j.state = 'waiting' or (j.state = 'working' and j.lease_until < now()))
    order by j.next_at,j.order_id limit 1 for update of j skip locked;
  if not found then return null; end if;
  update public.print_dispatch_jobs set state='working', attempts=attempts+1,
    lease=gen_random_uuid(),lease_until=now()+interval '30 minutes'
    where order_id=picked.order_id returning * into picked;
  select to_jsonb(o) into order_data from public.print_reorders o where o.id=picked.order_id;
  return jsonb_build_object('job',to_jsonb(picked),'order',order_data);
end $$;
revoke all on function public.claim_print_dispatch() from public, anon, authenticated;
grant execute on function public.claim_print_dispatch() to service_role;

create function public.start_print_smtp(p_order text, p_lease uuid) returns void
language plpgsql security invoker set search_path = '' as $$
begin
  perform 1 from public.print_reorders where id=p_order and state='ready' for share;
  if not found then raise exception 'Заказ отменён'; end if;
  update public.print_dispatch_jobs set state='sending',lease_until=now()+interval '5 minutes'
    where order_id=p_order and lease=p_lease and state='working' and lease_until>now();
  if not found then raise exception 'Право обработки заказа утрачено'; end if;
end $$;
grant update on public.print_reorders to service_role;
revoke all on function public.start_print_smtp(text,uuid) from public, anon, authenticated;
grant execute on function public.start_print_smtp(text,uuid) to service_role;

create function print_private.prevent_sent_cancel() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.print_dispatch_jobs j where j.order_id=new.id
    and j.state in ('sending','sent','uncertain')) then
    raise exception 'Отправка уже началась';
  end if;
  return new;
end $$;
revoke all on function print_private.prevent_sent_cancel() from public, anon, authenticated;
create trigger print_dispatch_prevent_cancel before update on public.print_reorders
for each row when (new.state = 'cancelled' and old.state <> 'cancelled')
execute function print_private.prevent_sent_cancel();

commit;
