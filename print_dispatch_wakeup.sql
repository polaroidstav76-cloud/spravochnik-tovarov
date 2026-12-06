-- Immediately wake the worker for a newly queued or approved order.
-- GitHub fine-grained repository token: Actions write, stored only in Vault.
create or replace function print_private.wake_dispatch_worker()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  dispatch_token text;
begin
  select decrypted_secret into dispatch_token from vault.decrypted_secrets
    where name = 'print_dispatch_github_token';
  if dispatch_token is not null then
    perform net.http_post(
      url := 'https://api.github.com/repos/polaroidstav76-cloud/spravochnik-tovarov/actions/workflows/print-dispatch.yml/dispatches',
      headers := jsonb_build_object('Authorization','Bearer ' || dispatch_token,
        'Accept','application/vnd.github+json','User-Agent','Cloudshop-Print'),
      body := '{"ref":"main"}'::jsonb
    );
  end if;
  return new;
end $$;
revoke all on function print_private.wake_dispatch_worker() from public, anon, authenticated;
create trigger print_dispatch_wake_insert after insert on public.print_dispatch_jobs
for each row when (new.state = 'waiting' and new.next_at <= now())
execute function print_private.wake_dispatch_worker();
create trigger print_dispatch_wake_approval after update on public.print_dispatch_jobs
for each row when (old.state = 'review' and new.state = 'waiting')
execute function print_private.wake_dispatch_worker();
