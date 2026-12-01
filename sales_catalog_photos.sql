alter table public.sales_catalog add column if not exists photos jsonb not null default '[]'::jsonb check (jsonb_typeof(photos)='array');
notify pgrst,'reload schema';
