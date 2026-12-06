alter table public.print_dispatch_jobs
  add column phase text,
  add column progress smallint check (progress between 0 and 100);
