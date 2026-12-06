-- Telegram v0.17 business rules for browser orders. Preserve existing rows and recipients.
begin;
alter table public.print_dispatch_settings add column if not exists letter text not null default '' check(length(letter)<=3000);
alter table public.print_dispatch_jobs add column if not exists review_until timestamptz;
alter table public.print_dispatch_jobs add column if not exists editor uuid;
alter table public.print_dispatch_jobs add column if not exists revision integer not null default 1;
alter table public.print_dispatch_jobs add column if not exists artifact jsonb not null default '{}';
alter table public.print_dispatch_jobs add column if not exists batch_root text;
alter table public.print_dispatch_jobs add column if not exists manifest jsonb;
alter table public.print_dispatch_jobs add column if not exists speed_bps bigint;
alter table public.print_dispatch_jobs add column if not exists eta_seconds integer;
alter table public.print_dispatch_jobs add column if not exists kind text not null default 'dispatch' check(kind in ('dispatch','validate'));
alter table public.print_reorders add column if not exists version integer not null default 1;
alter table public.print_reorders add column if not exists validated boolean not null default false;
alter table public.print_reorders add column if not exists validation_problem text;
alter table public.print_reorders add column if not exists owner_name text not null default '';
create or replace function print_private.record_owner_name() returns trigger language plpgsql security definer set search_path='' as $$
begin
 new.owner_name:=coalesce((select name from public.staff_accounts where user_id=new.owner_id),'Сотрудник');return new;
end $$;
revoke all on function print_private.record_owner_name() from public,anon,authenticated;
create trigger print_reorder_owner_name before insert on public.print_reorders for each row execute function print_private.record_owner_name();
alter table public.print_reorders drop constraint print_reorders_state_check;
alter table public.print_reorders add constraint print_reorders_state_check check(state in ('uploading','validating','ready','cancelled','rejected'));
alter table public.print_dispatch_jobs drop constraint print_dispatch_jobs_state_check;
alter table public.print_dispatch_jobs add constraint print_dispatch_jobs_state_check check(state in ('waiting','working','review','editing','sending','sent','uncertain','failed','invalidated'));

create or replace function print_private.assert_order_access(p_order text) returns public.print_reorders language plpgsql security definer set search_path='' as $$
declare o public.print_reorders;
begin
 if auth.uid() is null or not public.is_staff() then raise exception 'Требуется вход сотрудника';end if;
 select * into o from public.print_reorders where id=p_order;
 if not found then raise exception 'Нет доступа к заказу';end if;
 return o;
end $$;

create or replace function public.print_reorder_action(p_order text,p_action text,p_revision integer default null,p_payload jsonb default '{}') returns jsonb language plpgsql security definer set search_path='' as $$
declare o public.print_reorders;j public.print_dispatch_jobs;root text;
begin
 o:=print_private.assert_order_access(p_order);
 select coalesce(batch_root,order_id) into root from public.print_dispatch_jobs where order_id=p_order;
 select * into j from public.print_dispatch_jobs where order_id=coalesce(root,p_order) for update;
 if p_revision is not null and j.revision<>p_revision then raise exception 'Этот предпросмотр устарел. Обновите очередь.';end if;
 if p_action in ('edit','resume','approve') then
  if o.direction<>'dtf' or o.state<>'ready' then raise exception 'Это не активный ДТФ-заказ';end if;
  if p_action='edit' then
   if j.state not in ('review','editing') then raise exception 'Предпросмотр ещё не готов';end if;
   if j.state='editing' and j.editor<>auth.uid() then raise exception 'Макет уже исправляет другой сотрудник';end if;
   if exists(select 1 from public.print_dispatch_jobs where editor=auth.uid() and state='editing' and order_id<>j.order_id) then raise exception 'Сначала завершите исправление другого макета';end if;
   update public.print_dispatch_jobs set state='editing',editor=auth.uid(),review_until=null where order_id=j.order_id;
  elsif p_action='resume' then
   if j.state<>'editing' or (j.editor<>auth.uid() and not public.is_admin()) then raise exception 'Исправление принадлежит другому сотруднику';end if;
   update public.print_dispatch_jobs set state='review',editor=null,review_until=now()+interval '5 minutes',problem=null where order_id=j.order_id;
  else
   if j.state<>'review' then raise exception 'Макет сейчас нельзя отправить';end if;
   update public.print_dispatch_jobs set state='waiting',dtf_approved=true,review_until=null,next_at=now(),attempts=0 where order_id=j.order_id;
  end if;
 elsif p_action='replace' then
  if j.state<>'editing' or j.editor<>auth.uid() then raise exception 'Сначала нажмите «Исправить макет»';end if;
  select * into o from public.print_reorders where id=p_payload->>'replacement_id' and owner_id=auth.uid() and state='ready' and direction='dtf';
  if not found or jsonb_array_length(o.files)<>1 or o.files->0->>'finished_canvas'<>'true' or o.files->0->>'replacement_for'<>j.order_id then raise exception 'Загрузите исправленный PNG именно этого заказа';end if;
  if exists(select 1 from public.print_dispatch_jobs where order_id=o.id) then raise exception 'Этот файл уже принят';end if;
  insert into public.print_dispatch_jobs(order_id,recipient,batch_root) values(o.id,j.recipient,j.order_id);
  update public.print_dispatch_jobs set state='waiting',manifest=jsonb_build_array(to_jsonb(o)),dtf_approved=false,review_until=null,next_at=now(),attempts=0,artifact='{}',dtf_preview=null,revision=revision+1,problem=null where order_id=j.order_id;
 elsif p_action='retry' then
  if not public.is_admin() or j.state<>'failed' then raise exception 'Повтор доступен владельцу после остановки отправки';end if;
  update public.print_dispatch_jobs set state='waiting',attempts=0,next_at=now(),problem=null,lease=null,lease_until=null where order_id=j.order_id;
 elsif p_action in ('received','not_received') then
  if not public.is_admin() or j.state<>'uncertain' then raise exception 'Результат SMTP подтверждает владелец';end if;
  update public.print_dispatch_jobs set state=case when p_action='received' then 'sent' else 'waiting' end,attempts=0,next_at=now(),problem=null,lease=null,lease_until=null where order_id=j.order_id;
 else raise exception 'Неизвестное действие';end if;
 return jsonb_build_object('ok',true);
end $$;

-- Worker updates fan out to all orders included in the immutable direction batch.
create or replace function print_private.sync_batch_status() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.batch_root is null then
  update public.print_dispatch_jobs set state=new.state,attempts=new.attempts,next_at=new.next_at,problem=new.problem,sent_at=new.sent_at,phase=new.phase,progress=new.progress,speed_bps=new.speed_bps,eta_seconds=new.eta_seconds,review_until=new.review_until,editor=new.editor,revision=new.revision,dtf_approved=new.dtf_approved,dtf_preview=new.dtf_preview,artifact=new.artifact where batch_root=new.order_id;
 end if;
 return new;
end $$;
create trigger print_sync_batch_status after update on public.print_dispatch_jobs for each row execute function print_private.sync_batch_status();

create or replace function print_private.queue_order(p_order text) returns void language plpgsql security definer set search_path='' as $$
declare address text;o public.print_reorders;
begin
 o:=print_private.assert_order_access(p_order);
 if o.state<>'ready' or o.files->0 ? 'replacement_for' then raise exception 'Дождитесь проверки файлов или завершите исправление макета';end if;
 select recipient into address from public.print_dispatch_settings where direction=o.direction;
 if address is null then raise exception 'Владелец ещё не настроил почту партнёра';end if;
 insert into public.print_dispatch_jobs(order_id,recipient,revision) values(p_order,address,o.version) on conflict do nothing;
end $$;

create or replace function public.claim_print_dispatch() returns jsonb language plpgsql security invoker set search_path='' as $$
declare picked public.print_dispatch_jobs; data jsonb; current_msk timestamp:=now() at time zone 'Europe/Moscow';members jsonb;
begin
 perform pg_advisory_xact_lock(hashtext('cloudshop-print-dispatch'));
 update public.print_dispatch_jobs set state='uncertain',problem='Почта не подтвердила результат. Проверьте ящик перед повтором.' where batch_root is null and state='sending' and lease_until<now();
 update public.print_dispatch_jobs set state='waiting',dtf_approved=true,review_until=null,next_at=now(),attempts=0 where batch_root is null and state='review' and review_until<=now();
 insert into public.print_dispatch_jobs(order_id,recipient,revision)
 select o.id,s.recipient,o.version from public.print_reorders o join public.print_dispatch_settings s on s.direction=o.direction where o.state='ready' and not(o.files->0 ? 'replacement_for') and (o.direction in ('workshop','business') or (s.enabled and exists(select 1 from generate_series(0,7) n cross join unnest(s.hours) t where extract(isodow from current_msk::date-n)=any(s.days) and (current_msk::date-n)+t<=current_msk and (((current_msk::date-n)+t) at time zone 'Europe/Moscow')>=greatest(o.created,s.changed_at)))) on conflict do nothing;
    select j.* into picked from public.print_dispatch_jobs j join public.print_reorders o on o.id=j.order_id and (o.state='ready' or (o.state='validating' and j.kind='validate')) where j.batch_root is null and j.next_at<=now() and (j.state='waiting' or (j.state='working' and j.lease_until<now())) order by (j.kind='validate') desc,j.next_at,j.order_id limit 1 for update of j skip locked;
 if not found then return null;end if;
 if picked.attempts>=10 then update public.print_dispatch_jobs set state='failed',problem='10 попыток исчерпаны. Проверьте интернет, Диск и почту, затем начните новый цикл.' where order_id=picked.order_id;return null;end if;
 select to_jsonb(o) into data from public.print_reorders o where o.id=picked.order_id;
 if picked.manifest is null then
  if picked.kind='dispatch' and data->>'direction' in ('wideformat','dtf') then
   update public.print_dispatch_jobs j set batch_root=picked.order_id where j.order_id<>picked.order_id and j.batch_root is null and j.state='waiting' and j.attempts=0 and j.next_at<=now() and j.recipient=picked.recipient and exists(select 1 from public.print_reorders o where o.id=j.order_id and o.state='ready' and o.direction=data->>'direction');
  end if;
  select jsonb_agg(to_jsonb(o) order by o.created,o.id) into members from public.print_reorders o join public.print_dispatch_jobs j on j.order_id=o.id where j.order_id=picked.order_id or j.batch_root=picked.order_id;
  update public.print_dispatch_jobs set manifest=members where order_id=picked.order_id;
 else members:=picked.manifest;end if;
 update public.print_dispatch_jobs set state='working',attempts=attempts+1,lease=gen_random_uuid(),lease_until=now()+interval '30 minutes' where order_id=picked.order_id returning * into picked;
 data:=data||jsonb_build_object('sources',members,'letter',coalesce((select s.letter from public.print_dispatch_settings s where s.direction=data->>'direction'),''));
 return jsonb_build_object('job',to_jsonb(picked),'order',data);
end $$;

create or replace function print_private.require_file_validation() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.state='ready' and old.state='uploading' and not new.validated then new.state:='validating';end if;
 return new;
end $$;

create or replace function public.print_schedule_info() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not public.is_staff() then raise exception 'Требуется вход';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('direction',direction,'days',days,'hours',hours,'enabled',enabled)) from public.print_dispatch_settings),'[]'::jsonb);
end $$;
revoke all on function public.print_schedule_info() from public,anon;
grant execute on function public.print_schedule_info() to authenticated;

create table public.print_legacy_history(id text primary key,created timestamptz not null,direction text not null,data jsonb not null);
alter table public.print_legacy_history enable row level security;
revoke all on public.print_legacy_history from public,anon,authenticated;
grant select on public.print_legacy_history to authenticated;
create policy print_legacy_history_staff on public.print_legacy_history for select to authenticated using(public.is_staff());
create index print_legacy_history_created on public.print_legacy_history(created desc,id desc);
create or replace function public.search_print_queue(p_query text default '',p_before timestamptz default null,p_before_id text default null,p_limit integer default 100) returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not public.is_staff() then raise exception 'Требуется вход';end if;
 return coalesce((select jsonb_agg(row_data order by created desc,id desc) from(
 select o.created,o.id,to_jsonb(o)||jsonb_build_object('print_dispatch_jobs',case when j.order_id is null then null else (to_jsonb(j)-'recipient'-'manifest'-'lease'-'lease_until'-'dtf_preview'-'artifact')||jsonb_build_object('artifact',jsonb_strip_nulls(jsonb_build_object('png',j.artifact->'png','photoshop',j.artifact->'photoshop','photoshop_error',j.artifact->'photoshop_error'))) end) row_data
 from public.print_reorders o left join public.print_dispatch_jobs j on j.order_id=o.id
 where (coalesce(p_query,'')='' or position(lower(left(p_query,200)) in lower(o.branch||' '||o.owner_name||' '||o.files::text||' '||o.id))>0)
 and (p_before is null or (o.created,o.id)<(p_before,coalesce(p_before_id,'')))
 union all
 select h.created,h.id,h.data from public.print_legacy_history h where h.direction in ('wideformat','dtf','workshop','business') and (coalesce(p_query,'')='' or position(lower(left(p_query,200)) in lower(h.data::text))>0) and (p_before is null or (h.created,h.id)<(p_before,coalesce(p_before_id,'')))
 order by created desc,id desc limit greatest(1,least(coalesce(p_limit,100),200))
 ) result),'[]'::jsonb);
end $$;
revoke all on function public.search_print_queue(text,timestamptz,text,integer) from public,anon;
grant execute on function public.search_print_queue(text,timestamptz,text,integer) to authenticated;

create table print_private.send_confirmations(token uuid primary key default gen_random_uuid(),actor uuid not null,direction text not null,order_ids jsonb not null,fingerprint text not null,expires timestamptz not null default now()+interval '5 minutes',used boolean not null default false);
alter table print_private.send_confirmations enable row level security;
revoke all on print_private.send_confirmations from public,anon,authenticated;
create or replace function public.prepare_print_dispatch(p_order text) returns jsonb language plpgsql security definer set search_path='' as $$
declare o public.print_reorders;items jsonb;confirmation uuid;
begin
 o:=print_private.assert_order_access(p_order);
 perform pg_advisory_xact_lock(hashtext('cloudshop-print-dispatch'));
 select jsonb_agg(jsonb_build_object('id',r.id,'branch',r.branch,'files',r.files) order by r.created,r.id) into items from public.print_reorders r where r.state='ready' and r.direction=o.direction and (o.direction in ('wideformat','dtf') or r.id=p_order) and not(r.files->0 ? 'replacement_for') and not exists(select 1 from public.print_dispatch_jobs j where j.order_id=r.id);
 if items is null then raise exception 'Нет проверенных файлов, доступных для отправки';end if;
 delete from print_private.send_confirmations where expires<now()-interval '1 day';
 insert into print_private.send_confirmations(actor,direction,order_ids,fingerprint) values(auth.uid(),o.direction,items,md5(items::text)) returning token into confirmation;
 return jsonb_build_object('token',confirmation,'orders',items,'direction',o.direction);
end $$;
create or replace function public.confirm_print_dispatch(p_token uuid) returns void language plpgsql security definer set search_path='' as $$
declare c print_private.send_confirmations;items jsonb;address text;
begin
 if auth.uid() is null or not public.is_staff() then raise exception 'Требуется вход';end if;
 perform pg_advisory_xact_lock(hashtext('cloudshop-print-dispatch'));
 select * into c from print_private.send_confirmations where token=p_token and actor=auth.uid() and expires>now() and not used for update;
 if not found then raise exception 'Подтверждение устарело. Откройте состав заново.';end if;
 select jsonb_agg(jsonb_build_object('id',r.id,'branch',r.branch,'files',r.files) order by r.created,r.id) into items from public.print_reorders r where r.state='ready' and r.direction=c.direction and (c.direction in ('wideformat','dtf') or r.id in(select value->>'id' from jsonb_array_elements(c.order_ids))) and not(r.files->0 ? 'replacement_for') and not exists(select 1 from public.print_dispatch_jobs j where j.order_id=r.id);
 if md5(items::text) is distinct from c.fingerprint then raise exception 'Состав очереди изменился. Проверьте и подтвердите новый состав.';end if;
 select recipient into address from public.print_dispatch_settings where direction=c.direction;
 if address is null then raise exception 'Настройте почту партнёра';end if;
 insert into public.print_dispatch_jobs(order_id,recipient,revision) select r.id,address,r.version from public.print_reorders r where r.id in(select value->>'id' from jsonb_array_elements(items)) on conflict do nothing;
 update print_private.send_confirmations set used=true where token=p_token;
end $$;
revoke all on function public.prepare_print_dispatch(text),public.confirm_print_dispatch(uuid) from public,anon;
grant execute on function public.prepare_print_dispatch(text),public.confirm_print_dispatch(uuid) to authenticated;
create trigger print_validate_before_ready before update of state on public.print_reorders for each row execute function print_private.require_file_validation();
create or replace function print_private.enqueue_validation() returns trigger language plpgsql security definer set search_path='' as $$
begin
 insert into public.print_dispatch_jobs(order_id,recipient,kind,revision) values(new.id,'','validate',new.version) on conflict do nothing;
 return new;
end $$;
create trigger print_validation_job after update of state on public.print_reorders for each row when(new.state='validating' and old.state<>new.state) execute function print_private.enqueue_validation();

create or replace function public.finish_print_validation(p_order text,p_lease uuid,p_problem text default null) returns void language plpgsql security invoker set search_path='' as $$
begin
 perform 1 from public.print_dispatch_jobs where order_id=p_order and lease=p_lease and kind='validate' and state='working' for update;
 if not found then raise exception 'Право проверки заказа утрачено';end if;
 delete from public.print_dispatch_jobs where order_id=p_order;
 update public.print_reorders set state=case when p_problem is null then 'ready' else 'rejected' end,validated=p_problem is null,validation_problem=left(p_problem,1000) where id=p_order and state='validating';
end $$;
revoke all on function print_private.require_file_validation(),print_private.enqueue_validation(),public.finish_print_validation(text,uuid,text) from public,anon,authenticated;
grant execute on function public.finish_print_validation(text,uuid,text) to service_role;
grant delete on public.print_dispatch_jobs to service_role;

do $migration$
declare definition text;
begin
 definition:=pg_get_functiondef('print_private.create_order(text,bigint,text,jsonb,integer,integer)'::regprocedure);
 -- An earlier web migration escaped PostgreSQL regexes twice. Check the real extension.
 definition:=replace(definition,chr(92)||chr(92),chr(92));
 definition:=replace(definition,'  for file in select value from jsonb_array_elements(p_files) loop', $body$
  perform pg_advisory_xact_lock(hashtext('print-upload:'||p_direction));
  if p_direction='wideformat' and exists(select 1 from jsonb_array_elements(p_files) f join public.print_reorders o on o.direction='wideformat' and o.state in ('uploading','validating','ready') and o.id<>p_id cross join lateral jsonb_array_elements(o.files) prior_file where lower(prior_file->>'name')=lower(f->>'name') and not exists(select 1 from public.print_dispatch_jobs j where j.order_id=o.id and j.state='sent')) then raise exception 'В широкоформатной очереди уже есть файл с таким именем. Переименуйте файл.';end if;
  for file in select value from jsonb_array_elements(p_files) loop
    if p_direction='wideformat' and file->>'copies'<>'1' then raise exception 'Для широкоформатной печати копии не задаются';end if;
 $body$);
 execute definition;
end $migration$;

-- Changes invalidate the whole prepared batch before SMTP, never silently send stale artwork.
create or replace function print_private.prevent_dtf_reorder_edit() returns trigger language plpgsql security definer set search_path='' as $$
declare root text;j public.print_dispatch_jobs;
begin
 select coalesce(batch_root,order_id) into root from public.print_dispatch_jobs where order_id=old.id;
 if root is null then return new;end if;
 select * into j from public.print_dispatch_jobs where order_id=root for update;
 if j.state in ('sending','sent','uncertain') then raise exception 'Отправка уже началась. Проверьте результат у владельца.';end if;
 update public.print_dispatch_jobs set state='invalidated',problem='Состав изменён. Заказ будет собран заново.',lease=null,lease_until=null,dtf_preview=null,artifact='{}' where order_id=root;
 update public.print_reorders set version=version+1 where id<>old.id and id in(select order_id from public.print_dispatch_jobs where order_id=root or batch_root=root);
 new.version:=old.version+1;
 delete from public.print_dispatch_jobs where order_id=root or batch_root=root;
 return new;
end $$;
drop trigger print_dtf_freeze_files on public.print_reorders;
create trigger print_files_invalidate before update of files on public.print_reorders for each row when(old.files is distinct from new.files) execute function print_private.prevent_dtf_reorder_edit();
create trigger print_cancel_invalidate before update of state on public.print_reorders for each row when(new.state='cancelled' and old.state<>'cancelled') execute function print_private.prevent_dtf_reorder_edit();

-- Review material lives in a separate private bucket; no public links to customer files.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('print-artifacts','print-artifacts',false,524288000,array['application/octet-stream']) on conflict(id) do nothing;
create policy print_artifacts_staff_read on storage.objects for select to authenticated using(bucket_id='print-artifacts' and public.is_staff() and exists(select 1 from public.print_reorders o join public.print_dispatch_jobs j on j.order_id=o.id where split_part(name,'/',1)=coalesce(j.batch_root,j.order_id)));
alter policy print_reorders_read on public.print_reorders using(public.is_staff());

revoke all on function print_private.assert_order_access(text),print_private.sync_batch_status(),public.print_reorder_action(text,text,integer,jsonb) from public,anon;
grant execute on function public.print_reorder_action(text,text,integer,jsonb) to authenticated;
-- Only trusted server code claims work; no change to staff or anonymous privileges.
revoke all on function public.claim_print_dispatch() from public,anon,authenticated;
grant execute on function public.claim_print_dispatch() to service_role;
create or replace function print_private.request_dispatch_wakeup() returns void language plpgsql security definer set search_path='' as $$
declare token text;
begin
 select decrypted_secret into token from vault.decrypted_secrets where name='print_dispatch_github_token';
 if token is not null then perform net.http_post(url:='https://api.github.com/repos/polaroidstav76-cloud/spravochnik-tovarov/actions/workflows/print-dispatch.yml/dispatches',headers:=jsonb_build_object('Authorization','Bearer '||token,'Accept','application/vnd.github+json','User-Agent','Cloudshop-Print'),body:='{"ref":"main"}'::jsonb);end if;
end $$;

create or replace function print_private.dispatch_tick() returns void language plpgsql security definer set search_path='' as $$
declare current_msk timestamp:=now() at time zone 'Europe/Moscow';
begin
 perform pg_advisory_xact_lock(hashtext('cloudshop-print-dispatch'));
 update public.print_dispatch_jobs set state='waiting',dtf_approved=true,review_until=null,next_at=now(),attempts=0 where batch_root is null and state='review' and review_until<=now();
 insert into public.print_dispatch_jobs(order_id,recipient,revision)
 select o.id,s.recipient,o.version from public.print_reorders o join public.print_dispatch_settings s on s.direction=o.direction where o.state='ready' and not(o.files->0 ? 'replacement_for') and (o.direction in ('workshop','business') or (s.enabled and exists(select 1 from generate_series(0,7) n cross join unnest(s.hours) t where extract(isodow from current_msk::date-n)=any(s.days) and (current_msk::date-n)+t<=current_msk and (((current_msk::date-n)+t) at time zone 'Europe/Moscow')>=greatest(o.created,s.changed_at)))) on conflict do nothing;
 if exists(select 1 from public.print_dispatch_jobs where batch_root is null and ((state='waiting' and next_at<=now()) or (state in ('working','sending') and lease_until<now()))) then perform print_private.request_dispatch_wakeup();end if;
end $$;
revoke all on function print_private.request_dispatch_wakeup(),print_private.dispatch_tick() from public,anon,authenticated;

do $migration$ declare definition text;begin
 definition:=pg_get_functiondef('print_private.vpn_list(bigint)'::regprocedure);
 execute replace(definition,'print_private.vpn_list(', 'print_private.vpn_list_telegram(');
end $migration$;
revoke all on function print_private.vpn_list_telegram(bigint) from public,anon,authenticated;
create or replace function print_private.vpn_list(p_shift_id bigint) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare old_notices jsonb;branch_name text;site_notices jsonb;
begin
 if auth.uid() is null or not public.is_staff() then raise exception 'Требуется вход';end if;
 old_notices:=print_private.vpn_list_telegram(p_shift_id);
 select b.name into branch_name from public.sales_shifts s join public.sales_branches b on b.id=s.branch_id where s.id=p_shift_id and s.status='open';
 select coalesce(jsonb_agg(jsonb_build_object('id','web:'||s.direction||':'||due::text,'kind','scheduled','direction',s.direction,'due_at',due,'until',due,'review_required',coalesce(branch_name='Тухачевского 26/4',false))),'[]'::jsonb) into site_notices
 from public.print_dispatch_settings s cross join generate_series(0,1) n cross join unnest(s.hours)t
 cross join lateral (select (((now() at time zone 'Europe/Moscow')::date+n)+t) at time zone 'Europe/Moscow' due)d
 where s.enabled and s.direction in ('wideformat','dtf') and extract(isodow from (now() at time zone 'Europe/Moscow')::date+n)=any(s.days) and now()>=due-interval '30 minutes' and now()<due;
 return old_notices||site_notices;
end $$;
select cron.schedule('cloudshop-print-minute','* * * * *','select print_private.dispatch_tick()');
commit;
