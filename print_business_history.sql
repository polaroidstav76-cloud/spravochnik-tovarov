alter table public.print_dispatch_settings drop constraint print_dispatch_settings_direction_check;
alter table public.print_dispatch_settings add constraint print_dispatch_settings_direction_check
  check (direction in ('wideformat','workshop','business'));

alter table public.print_dispatch_jobs add column sent_at timestamptz;

create function print_private.record_print_sent_time() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.state = 'sent' and old.state <> 'sent' then
    new.sent_at := statement_timestamp();
  end if;
  return new;
end $$;
create trigger print_dispatch_sent_time before update of state on public.print_dispatch_jobs
for each row execute function print_private.record_print_sent_time();
