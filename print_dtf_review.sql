alter table public.print_dispatch_settings drop constraint print_dispatch_settings_direction_check;
alter table public.print_dispatch_settings add constraint print_dispatch_settings_direction_check
  check (direction in ('wideformat','workshop','business','dtf'));
alter table public.print_dispatch_jobs drop constraint print_dispatch_jobs_state_check;
alter table public.print_dispatch_jobs add constraint print_dispatch_jobs_state_check
  check (state in ('waiting','working','review','sending','sent','uncertain','failed'));
alter table public.print_dispatch_jobs add column dtf_approved boolean not null default false;
alter table public.print_dispatch_jobs add column dtf_preview text
  check (length(dtf_preview) <= 5000000);

create function print_private.approve_dtf(p_order text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'Требуется доступ администратора'; end if;
  perform 1 from public.print_reorders where id=p_order and direction='dtf' and state='ready' for share;
  if not found then raise exception 'Заказ недоступен'; end if;
  update public.print_dispatch_jobs set state='waiting',dtf_approved=true,dtf_preview=null,next_at=now()
    where order_id=p_order and state='review' and dtf_preview is not null;
  if not found then raise exception 'Актуальный предпросмотр ещё не готов'; end if;
end $$;

create function public.approve_print_dtf(p_order text) returns void
language sql security invoker set search_path = '' as $$
  select print_private.approve_dtf(p_order)
$$;
revoke all on function print_private.approve_dtf(text),public.approve_print_dtf(text) from public,anon;
grant execute on function print_private.approve_dtf(text),public.approve_print_dtf(text) to authenticated;

create function print_private.prevent_dtf_reorder_edit() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.print_dispatch_jobs where order_id=new.id
             and state in ('working','review','waiting','sending','sent','uncertain')) then
    raise exception 'Холст уже поставлен в очередь. Отмените заказ и загрузите исправленный комплект.';
  end if;
  return new;
end $$;
revoke all on function print_private.prevent_dtf_reorder_edit() from public,anon,authenticated;
create trigger print_dtf_freeze_files before update of files on public.print_reorders
for each row when (old.direction='dtf' and old.files is distinct from new.files)
execute function print_private.prevent_dtf_reorder_edit();
