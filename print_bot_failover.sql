-- One logical bot, two device credentials, a fenced lease and a durable metadata queue.
create schema if not exists print_runtime_private;
revoke all on schema print_runtime_private from public,anon,authenticated;
create table print_runtime_private.clusters(id uuid primary key default gen_random_uuid(),bot_id bigint unique not null,source_device uuid not null references print_private.devices(id),lease_peer uuid,epoch bigint not null default 0,lease_until timestamptz not null default '-infinity',revision bigint not null default 0,snapshot jsonb,created_at timestamptz not null default now());
create table print_runtime_private.peers(id uuid primary key default gen_random_uuid(),cluster uuid not null references print_runtime_private.clusters(id),role text not null check(role in ('primary','backup')),branch_id bigint not null references public.sales_branches(id),label text not null,token_hash text unique not null,active boolean not null default true,last_seen timestamptz not null default now());
create unique index runtime_active_role on print_runtime_private.peers(cluster,role) where active;
create table print_runtime_private.pairs(code_hash text primary key,cluster uuid not null references print_runtime_private.clusters(id),expires timestamptz not null,used boolean not null default false);
create table print_runtime_private.events(cluster uuid not null references print_runtime_private.clusters(id),event_key text not null,payload jsonb not null,done boolean not null default false,created timestamptz not null default now(),primary key(cluster,event_key));
create index runtime_pending_events on print_runtime_private.events(cluster,created) where not done;
create table print_runtime_private.mail(cluster uuid not null references print_runtime_private.clusters(id),batch text not null,peer uuid not null references print_runtime_private.peers(id),nonce text not null,status text not null check(status in ('submitting','sent','not_sent','uncertain')),updated timestamptz not null default now(),primary key(cluster,batch));
alter table print_runtime_private.clusters enable row level security;
alter table print_runtime_private.peers enable row level security;
alter table print_runtime_private.pairs enable row level security;
alter table print_runtime_private.events enable row level security;
alter table print_runtime_private.mail enable row level security;
revoke all on all tables in schema print_runtime_private from public,anon,authenticated;
create policy no_clients on print_runtime_private.clusters for all to authenticated using(false) with check(false);
create policy no_clients on print_runtime_private.peers for all to authenticated using(false) with check(false);
create policy no_clients on print_runtime_private.pairs for all to authenticated using(false) with check(false);
create policy no_clients on print_runtime_private.events for all to authenticated using(false) with check(false);
create policy no_clients on print_runtime_private.mail for all to authenticated using(false) with check(false);
create function print_runtime_private.api(p_action text,p_token text,p_payload jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c print_runtime_private.clusters;p print_runtime_private.peers;s print_private.devices;pair print_runtime_private.pairs;raw text;bid bigint;target_branch bigint;fresh boolean:=false;is_active boolean;item jsonb;mailrow print_runtime_private.mail;result jsonb;key text;
begin
 if octet_length(p_payload::text)>2200000 then raise exception 'Метаданные очереди больше 2 МБ. Отправка остановлена: требуется сопровождение.';end if;
 if p_action='create' then
  if coalesce(p_token,'')!~'^[a-f0-9]{64}$' then raise sqlstate 'PT401' using message='Подключите основной компьютер к Клаудшопу';end if;
  select * into s from print_private.devices where active and role='source' and token_hash=encode(sha256(convert_to(p_token,'UTF8')),'hex') for update;
  if not found or not exists(select 1 from public.sales_branches where id=s.branch_id and name='Тухачевского 26/10') then raise sqlstate 'PT403' using message='Основной компьютер нужно подключить к Тухачевского 26/10';end if;
  if coalesce(p_payload->>'bot_id','')!~'^[0-9]{1,16}$' then raise exception 'Неверный ID бота';end if;bid:=(p_payload->>'bot_id')::bigint;
  perform pg_advisory_xact_lock(hashtextextended('print-runtime:'||bid::text,0));
  insert into print_runtime_private.clusters(bot_id,source_device) values(bid,s.id) on conflict(bot_id) do nothing;
  select * into c from print_runtime_private.clusters where bot_id=bid for update;
  if c.source_device<>s.id then
   if not exists(select 1 from print_private.devices d where d.id=c.source_device and d.branch_id=s.branch_id) then raise sqlstate 'PT403' using message='Этот бот подключён к другому основному устройству';end if;
   update print_runtime_private.clusters set source_device=s.id where id=c.id;
  end if;
  update print_runtime_private.peers set active=false where cluster=c.id and role='primary' and active;
  raw:=encode(extensions.gen_random_bytes(32),'hex');
  insert into print_runtime_private.peers(cluster,role,branch_id,label,token_hash) values(c.id,'primary',s.branch_id,left(coalesce(p_payload->>'label','Основной'),80),encode(sha256(convert_to(raw,'UTF8')),'hex')) returning * into p;
  return jsonb_build_object('token',raw,'cluster',c.id,'role',p.role);
 elsif p_action='join' then
  if coalesce(p_payload->>'code','')!~'^[a-f0-9]{32}$' then raise exception 'Неверный код резервного компьютера';end if;
  select * into pair from print_runtime_private.pairs where code_hash=encode(sha256(convert_to(p_payload->>'code','UTF8')),'hex') and not used and expires>now() for update;
  if not found then raise sqlstate 'PT401' using message='Код резерва неверный или истёк';end if;
  select * into c from print_runtime_private.clusters where id=pair.cluster for update;
  if c.bot_id<>coalesce((p_payload->>'bot_id')::bigint,0) then raise exception 'На резерве указан другой Telegram-бот';end if;
  select id into target_branch from public.sales_branches where name='Тухачевского 26/4';
  if target_branch is null then raise exception 'Не найден резервный филиал';end if;
  update print_runtime_private.peers set active=false where cluster=c.id and role='backup' and active;
  raw:=encode(extensions.gen_random_bytes(32),'hex');
  insert into print_runtime_private.peers(cluster,role,branch_id,label,token_hash) values(c.id,'backup',target_branch,left(coalesce(p_payload->>'label','Резерв'),80),encode(sha256(convert_to(raw,'UTF8')),'hex')) returning * into p;
  update print_runtime_private.pairs set used=true where code_hash=pair.code_hash;
  return jsonb_build_object('token',raw,'cluster',c.id,'role',p.role);
 end if;
 if coalesce(p_token,'')!~'^[a-f0-9]{64}$' then raise sqlstate 'PT401' using message='Нет доступа резервирования';end if;
 select * into p from print_runtime_private.peers where active and token_hash=encode(sha256(convert_to(p_token,'UTF8')),'hex');
 if not found then raise sqlstate 'PT401' using message='Компьютер отключён от резервирования';end if;
 select * into c from print_runtime_private.clusters where id=p.cluster for update;
 if p_action='code' then
  if p.role<>'primary' then raise sqlstate 'PT403' using message='Код создаётся на основном компьютере';end if;
  raw:=encode(extensions.gen_random_bytes(16),'hex');insert into print_runtime_private.pairs values(encode(sha256(convert_to(raw,'UTF8')),'hex'),c.id,now()+interval '1 day',false);
  return jsonb_build_object('code',raw);
 elsif p_action='enqueue' then
  item:=p_payload->'event';key:=p_payload->>'key';
  if coalesce(length(key),0) not between 1 and 150 or jsonb_typeof(item) is distinct from 'object' or octet_length(item::text)>32768 or coalesce(item->>'kind','') not in ('message','callback','album') then raise exception 'Неверное событие бота';end if;
  insert into print_runtime_private.events(cluster,event_key,payload) values(c.id,key,item) on conflict do nothing;
  return jsonb_build_object('saved',true);
 elsif p_action='pulse' then
  if c.bot_id<>coalesce((p_payload->>'bot_id')::bigint,0) or p_payload->>'protocol'<>'1' then raise exception 'Несовместимая программа резерва';end if;
  update print_runtime_private.peers set last_seen=now() where id=p.id;
  -- Return to a healthy primary only at a safe idle boundary.
  if c.lease_peer=p.id and p.role='backup' and coalesce((p_payload->>'idle')::boolean,false) and exists(select 1 from print_runtime_private.peers where cluster=c.id and role='primary' and active and last_seen>now()-interval '20 seconds') then
   update print_runtime_private.clusters set lease_peer=null,lease_until=now() where id=c.id returning * into c;
  elsif c.lease_peer=p.id or c.lease_until<=now() then
   if (c.lease_peer=p.id and c.lease_until>now()) or p.role='primary' or (c.snapshot is not null and not exists(select 1 from print_runtime_private.peers where cluster=c.id and role='primary' and active and last_seen>now()-interval '55 seconds')) then
    fresh:=c.lease_peer is distinct from p.id or c.lease_until<=now();
    update print_runtime_private.clusters set lease_peer=p.id,epoch=epoch+case when fresh then 1 else 0 end,lease_until=now()+interval '45 seconds' where id=c.id returning * into c;
   end if;
  end if;
  is_active:=c.lease_peer=p.id and c.lease_until>now();
  return jsonb_build_object('active',is_active,'epoch',c.epoch,'ttl',45,'revision',c.revision,'snapshot',case when is_active and (fresh or coalesce((p_payload->>'want_state')::boolean,false)) then c.snapshot else null end,'fresh',fresh,'role',p.role,'jobs',case when is_active then coalesce((select jsonb_agg(jsonb_build_object('batch',batch,'status',status)) from print_runtime_private.mail where cluster=c.id and updated>now()-interval '31 days'),'[]'::jsonb) else '[]'::jsonb end);
 elsif p_action='mail_result' then
  if p_payload->>'status' not in ('sent','not_sent','uncertain') then raise exception 'Неверный результат почты';end if;
  update print_runtime_private.mail set status=p_payload->>'status',updated=now() where cluster=c.id and batch=p_payload->>'batch' and peer=p.id and nonce=p_payload->>'nonce' and status='submitting';
  if not found then raise sqlstate 'PT409' using message='Результат письма уже изменён. Проверьте ящик';end if;
  return jsonb_build_object('saved',true);
 end if;
 -- All actions below require the current unexpired fencing epoch.
 if c.lease_peer is distinct from p.id or c.lease_until<=now() or c.epoch<>coalesce((p_payload->>'epoch')::bigint,-1) then raise sqlstate 'PT409' using message='Этот компьютер больше не активный. Работа передана резерву';end if;
 if p_action in ('checkpoint','mail_claim') then
  if jsonb_typeof(p_payload->'snapshot'->'tables') is distinct from 'object' or jsonb_typeof(p_payload->'snapshot'->'config') is distinct from 'object' then raise exception 'Неверный журнал очереди';end if;
  if c.revision<>coalesce((p_payload->>'revision')::bigint,-1) then raise sqlstate 'PT409' using message='Журнал очереди изменился. Обновите программу';end if;
  if p_action='mail_claim' then
   key:=p_payload->>'batch';if coalesce(key,'')!~'^[a-f0-9]{32}$' then raise exception 'Неверный заказ';end if;
   select * into mailrow from print_runtime_private.mail where cluster=c.id and batch=key;
   if found and mailrow.status<>'not_sent' then raise sqlstate 'PT409' using message='Письмо уже отправляется или требует проверки. Повтор остановлен';end if;
   raw:=encode(extensions.gen_random_bytes(32),'hex');
   insert into print_runtime_private.mail(cluster,batch,peer,nonce,status) values(c.id,key,p.id,raw,'submitting') on conflict(cluster,batch) do update set peer=excluded.peer,nonce=excluded.nonce,status='submitting',updated=now();
  end if;
  update print_runtime_private.clusters set snapshot=p_payload->'snapshot',revision=revision+1 where id=c.id returning * into c;
  if p_action='checkpoint' and p_payload->>'done' is not null then update print_runtime_private.events set done=true where cluster=c.id and event_key=p_payload->>'done';end if;
  return jsonb_build_object('revision',c.revision,'nonce',raw);
 elsif p_action='next' then
  select jsonb_build_object('key',event_key,'event',payload) into result from print_runtime_private.events where cluster=c.id and not done order by created,event_key limit 1;
  return coalesce(result,'null'::jsonb);
 elsif p_action='resolve_mail' then
  select * into mailrow from print_runtime_private.mail where cluster=c.id and batch=p_payload->>'batch';
  if mailrow.status='sent' and not (p_payload->>'received')::boolean then raise exception 'Почта уже подтвердила отправку. Повтор остановлен';end if;
  update print_runtime_private.mail set status=case when (p_payload->>'received')::boolean then 'sent' else 'not_sent' end,updated=now() where cluster=c.id and batch=p_payload->>'batch';
  return jsonb_build_object('saved',true);
 elsif p_action='release' then
  update print_runtime_private.clusters set lease_until=now() where id=c.id;return jsonb_build_object('saved',true);
 else raise exception 'Неизвестное действие';end if;
end $$;
create function public.print_runtime_api(p_action text,p_token text,p_payload jsonb) returns jsonb language sql security invoker set search_path='' as $$select print_runtime_private.api(p_action,p_token,p_payload)$$;
revoke all on function print_runtime_private.api(text,text,jsonb),public.print_runtime_api(text,text,jsonb) from public,anon,authenticated;
grant usage on schema print_runtime_private to service_role;
grant execute on function print_runtime_private.api(text,text,jsonb),public.print_runtime_api(text,text,jsonb) to service_role;
