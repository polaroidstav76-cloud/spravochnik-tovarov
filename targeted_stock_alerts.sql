create table inventory_private.urgent_links(request_id bigint primary key references public.stock_requests(id) on delete cascade,storage_branch_id bigint not null);
alter table inventory_private.urgent_links enable row level security;
revoke all on inventory_private.urgent_links from public,anon,authenticated;
create table inventory_private.telegram_outbox(
 id bigint generated always as identity primary key,request_id bigint not null references public.stock_requests(id) on delete cascade,
 chat_id bigint not null,body text not null,created_at timestamptz not null default now(),http_id bigint,
 attempts integer not null default 0,next_attempt timestamptz not null default now(),sent_at timestamptz,error text,unique(request_id,chat_id)
);
alter table inventory_private.telegram_outbox enable row level security;
revoke all on inventory_private.telegram_outbox from public,anon,authenticated;
create function inventory_private.dispatch() returns void language plpgsql security definer set search_path='' as $$
declare o inventory_private.telegram_outbox;resp record;tok text;rid bigint;
begin
 perform pg_advisory_xact_lock(202612,1001);
 for o in select * from inventory_private.telegram_outbox where sent_at is null and http_id is not null for update skip locked loop
  select * into resp from net._http_response where id=o.http_id;
  if found then
   if resp.status_code=200 and (case when pg_input_is_valid(resp.content,'jsonb') then resp.content::jsonb->>'ok'='true' else false end) then
    update inventory_private.telegram_outbox set sent_at=now(),error=null where id=o.id;
   else update inventory_private.telegram_outbox set http_id=null,error='Telegram не подтвердил уведомление',next_attempt=now()+interval '1 minute' where id=o.id;end if;
  elsif o.next_attempt<now() then
   update inventory_private.telegram_outbox set http_id=null,error='Нет подтверждения доставки',next_attempt=now()+interval '1 minute' where id=o.id;
  end if;
 end loop;
 select decrypted_secret into tok from vault.decrypted_secrets where name='telegram_bot_token';if tok is null then return;end if;
 for o in select q.* from inventory_private.telegram_outbox q join public.report_recipients r on r.chat_id=q.chat_id and r.active where q.sent_at is null and q.http_id is null and q.next_attempt<=now() and q.attempts<10 order by q.id limit 10 for update of q skip locked loop
  begin
   rid:=net.http_post(url:='https://api.telegram.org/bot'||tok||'/sendMessage',headers:='{"Content-Type":"application/json"}'::jsonb,body:=jsonb_build_object('chat_id',o.chat_id,'text',o.body),timeout_milliseconds:=10000);
   update inventory_private.telegram_outbox set http_id=rid,attempts=attempts+1,next_attempt=now()+interval '2 minutes' where id=o.id;
  exception when others then update inventory_private.telegram_outbox set attempts=attempts+1,error='Не удалось передать уведомление Telegram',next_attempt=now()+interval '1 minute' where id=o.id;end;
 end loop;
end $$;
create function inventory_private.name_key(s text) returns text language sql immutable set search_path='' as $$select regexp_replace(translate(lower(coalesce(s,'')),'ёх×','еxx'),'[^a-zа-я0-9]','','g')$$;
create function inventory_private.needs(p_items jsonb) returns table(material_id bigint,qty numeric) language sql stable security definer set search_path='' as $$
 with lines as(select (x->>'catalog_id')::bigint cid,(x->>'quantity')::numeric q,nullif(x->>'variant_material_id','')::bigint variant from jsonb_array_elements(p_items)x),requirements as(
 select m.id mid,case when n.per_line then n.qty else n.qty*l.q end need from lines l join public.stock_norms n on n.catalog_id=l.cid and n.active join public.stock_materials m on m.id=n.material_id
 where m.order_stock_watch and m.is_active and not m.archived and not m.no_track and cardinality(m.var_sizes)+cardinality(m.var_colors)=0 and l.q>0
 union all
 select m.id,l.q*coalesce(n.qty,1) from lines l join public.stock_materials m on m.id=coalesce((select a.new_id from inventory_private.aliases a where a.old_id=l.variant),l.variant)
 left join public.stock_norms n on n.material_id=m.parent_id and n.catalog_id=l.cid and n.active
 where m.order_stock_watch and m.is_active and not m.archived and not m.no_track and (m.variant_catalog_id=l.cid or n.id is not null) and l.q>0
 ) select mid,sum(need) from requirements group by mid
$$;
create function inventory_private.api(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare a record;bid bigint;producer bigint;items jsonb:=coalesce(p_data->'items','[]');rows jsonb;target jsonb;mid bigint;rid bigint;mat public.stock_materials;who text;message text;who_branch text;wanted numeric;pack numeric;qty numeric;created boolean:=false;
begin
 if auth.uid() is null or not public.is_staff() then raise sqlstate 'PT403' using message='Войдите в свой аккаунт';end if;
 if p_action not in('check','urgent') or p_action is null then raise exception 'Неизвестное действие';end if;
 if not public.is_admin() and not exists(select 1 from public.staff_accounts sa where sa.user_id=auth.uid() and sa.active and sa.person_id=(p_data->>'person_id')::bigint) then raise sqlstate 'PT403' using message='Откройте смену из своего аккаунта';end if;
 select * into a from public.stock_actor((p_data->>'shift_id')::bigint,(p_data->>'person_id')::bigint);
 bid:=case when a.is_admin then coalesce((p_data->>'branch_id')::bigint,a.branch_id) else a.branch_id end;
 if bid is null or not exists(select 1 from public.sales_branches b where b.id=bid and not b.is_test) then raise exception 'Выберите рабочий филиал';end if;
 producer:=coalesce((p_data->>'producer_branch_id')::bigint,bid);
 if not exists(select 1 from public.sales_branches where id=producer and not is_test) then raise exception 'Выберите филиал исполнения';end if;
 if jsonb_typeof(items)<>'array' or jsonb_array_length(items)>500 then raise exception 'Слишком много позиций';end if;
 if exists(select 1 from jsonb_array_elements(items)x where (x->>'quantity')::numeric is null or (x->>'quantity')::numeric<=0 or (x->>'quantity')::numeric>1000000) then raise exception 'Проверьте количество';end if;
 if p_action='urgent' then
  mid:=(p_data->>'material_id')::bigint;if mid is null then raise exception 'Выберите материал';end if;
  -- Covers simultaneous clicks from different computers of the same branch.
  perform pg_advisory_xact_lock(hashtextextended('stock-urgent:'||bid||':'||mid,0));
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('material_id',m.id,'name',m.name,'unit',m.unit,'required',n.qty,'available',balance.q,'missing',n.qty-greatest(balance.q,0),'place_id',place.store_id,'place_name',bn.name,'request_id',existing.id) order by m.name),'[]') into rows
 from inventory_private.needs(items)n join public.stock_materials m on m.id=n.material_id
 cross join lateral(select case when m.in_workshop then public.stock_workshop_id() when m.store_branch_id is not null then m.store_branch_id else producer end store_id)place
 join public.sales_branches bn on bn.id=place.store_id
 cross join lateral(select coalesce(sum(s.qty),0) q from public.stock_moves s where s.material_id=m.id and s.branch_id=place.store_id and s.cancelled_at is null)balance
 left join lateral(select r.id from public.stock_requests r left join public.purchase_catalog pc on pc.id=r.supplier_item_id where r.branch_id=bid and r.status<>'bought'
 and (r.material_id=m.id or pc.material_id=m.id or inventory_private.name_key(r.name)=inventory_private.name_key(m.name)) order by r.id limit 1)existing on true
 where balance.q<n.qty;
 if p_action='check' then return jsonb_build_object('branch_id',bid,'shortages',rows);end if;
 select value into target from jsonb_array_elements(rows) where (value->>'material_id')::bigint=mid;
 if target is null then return jsonb_build_object('created',false,'available',true,'shortages',rows);end if;
 if target->>'request_id' is not null then return jsonb_build_object('created',false,'already_added',true,'request_id',target->'request_id','shortages',rows);end if;
 select * into mat from public.stock_materials where id=mid;
 wanted:=(target->>'missing')::numeric;pack:=case when mat.pack_qty>0 then mat.pack_qty else 1 end;qty:=ceil(wanted/pack);
 who:=coalesce(a.person_name,'Администратор');select name into who_branch from public.sales_branches where id=bid;
 insert into public.stock_requests(branch_id,person_name,material_id,name,qty,urgent,comment)
 values(bid,who,mid,mat.name,qty,true,'СРОЧНО · из предупреждения при оформлении заказа. Нужно: '||(target->>'required')||' '||mat.unit||'; в наличии: '||(target->>'available')||'. Склад: '||(target->>'place_name')||'.') returning id into rid;
 insert into inventory_private.urgent_links values(rid,(target->>'place_id')::bigint);
 message:='🚨 Срочная закупка из заказа'||E'\nФилиал: '||who_branch||E'\nСотрудник: '||who||E'\nТовар: '||mat.name||E'\nНе хватает: '||wanted||' '||mat.unit||E'\nЗаказать: '||qty||case when pack>1 then ' уп. по '||pack||' '||mat.unit else ' '||mat.unit end||E'\nСклад: '||(target->>'place_name')||E'\nЗаявка №'||rid;
 insert into inventory_private.telegram_outbox(request_id,chat_id,body) select rid,chat_id,message from public.report_recipients where active on conflict do nothing;
 begin perform inventory_private.dispatch();exception when others then null;end;
 return jsonb_build_object('created',true,'request_id',rid,'telegram_queued',exists(select 1 from inventory_private.telegram_outbox where request_id=rid),'qty',qty);
end $$;
create function public.stock_order_api(p_action text,p_data jsonb default '{}') returns jsonb language sql security invoker set search_path='' as $$ select inventory_private.api(p_action,p_data) $$;
revoke all on all functions in schema inventory_private from public,anon,authenticated;
grant execute on function inventory_private.api(text,jsonb) to authenticated;
revoke all on function public.stock_order_api(text,jsonb) from public,anon;
grant execute on function public.stock_order_api(text,jsonb) to authenticated;
select cron.schedule('stock-urgent-telegram','* * * * *','select inventory_private.dispatch()');
notify pgrst,'reload schema';
-- A selected color/size is mandatory for monitored variant products, also on the server.
create function inventory_private.require_variant() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from public.stock_norms n join public.stock_materials p on p.id=n.material_id where n.catalog_id=new.catalog_id and n.active and p.order_stock_watch and cardinality(p.var_sizes)+cardinality(p.var_colors)>0) then
  new.variant_material_id:=coalesce((select new_id from inventory_private.aliases where old_id=new.variant_material_id),new.variant_material_id);
  if not exists(select 1 from public.stock_materials m join public.stock_norms n on n.material_id=m.parent_id and n.catalog_id=new.catalog_id and n.active where m.id=new.variant_material_id and m.is_active and not m.archived) then raise exception 'Выберите цвет и размер товара перед оформлением';end if;
 end if;
 return new;
end $$;
revoke all on function inventory_private.require_variant() from public,anon,authenticated;
create trigger stock_order_require_variant before insert or update of catalog_id,variant_material_id on public.sale_items for each row execute function inventory_private.require_variant();

create trigger stock_order_variant_change after update of variant_material_id on public.sale_items for each row when(old.variant_material_id is distinct from new.variant_material_id and old.quantity is not distinct from new.quantity and old.catalog_id is not distinct from new.catalog_id) execute function public.stock_trg_sale_item();

-- Charge the requesting branch as before, but put urgent material into its actual warehouse.
create function inventory_private.route_urgent_receipt() returns trigger language plpgsql security definer set search_path='' as $$
declare dest bigint;
begin
 if new.kind<>'receipt' or new.purchase_line_id is null or coalesce(current_setting('purchase.receiving_write',true),'')<>'1' then return new;end if;
 select m.store_branch_id into dest from public.stock_materials m where m.id=new.material_id and m.order_stock_watch and lower(m.name) ~ '^(фоторамк|рамк)' and m.store_branch_id is not null;
 if dest is null then
 select case when m.in_workshop then public.stock_workshop_id() when m.store_branch_id is not null then m.store_branch_id else u.storage_branch_id end into dest
 from purchase_private.received_lines l join public.purchase_batches b on b.id=l.batch_id
 join inventory_private.urgent_links u on u.request_id=(b.lines->(l.position-1)->>'request_id')::bigint
 join public.stock_materials m on m.id=new.material_id where l.id=new.purchase_line_id;
 end if;
 if dest is not null then new.branch_id:=dest;new.comment:=coalesce(new.comment,'Закупка администратора')||' · приход на склад срочной заявки';end if;
 return new;
end $$;
revoke all on function inventory_private.route_urgent_receipt() from public,anon,authenticated;
create trigger stock_order_urgent_receipt before insert on public.stock_moves for each row execute function inventory_private.route_urgent_receipt();
