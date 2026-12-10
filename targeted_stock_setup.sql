do $$begin
 if not exists(select 1 from public.sales_branches where id=5 and name like '%26/4%')
 or not exists(select 1 from public.stock_materials where id=5 and name='Кружка белая')
 or not exists(select 1 from public.stock_materials where id=225 and name='Подрамники')
 or not exists(select 1 from public.sales_catalog where id=91 and name='Холст 40х60+20х30') then raise exception 'Этот набор связей предназначен только для проверенного прайса ПОЛАРОИД';end if;
end $$;
-- Specific order shortages only. Existing movements are never overwritten.
create schema inventory_private;
revoke all on schema inventory_private from public,anon;
grant usage on schema inventory_private to authenticated;
create table inventory_private.setup_backup(key text primary key,data jsonb not null,created_at timestamptz not null default now());
insert into inventory_private.setup_backup values('materials',(select jsonb_agg(to_jsonb(m)) from public.stock_materials m),now()),('norms',(select jsonb_agg(to_jsonb(n)) from public.stock_norms n),now());
create table inventory_private.aliases(old_id bigint primary key,new_id bigint not null);
alter table inventory_private.setup_backup enable row level security;
alter table inventory_private.aliases enable row level security;
revoke all on all tables in schema inventory_private from public,anon,authenticated;
alter table public.stock_materials add column order_stock_watch boolean not null default false;
create function inventory_private.watched(p_name text) returns boolean language plpgsql immutable set search_path='' as $$
declare n text:=lower(replace(p_name,'ё','е'));s text[];
begin
 if n ~ '^(бейдж|брелок.фотоальбом|кружка белая|кружка хамелеон|металл \(заготовка\)|принт на металле|пазл|фотопазл|пенокартон|пластик.*пвх|подрамник [0-9]|подушка$|подушка \(40|флипбук|футболка.*принт|футболка наша|шоппер)' then return true;end if;
 if n ~ '^(фоторамк|рамк)' then s:=regexp_match(n,'([0-9]+)\s*[xх×]\s*([0-9]+)');return s is not null and least(s[1]::int,s[2]::int)>=30 and greatest(s[1]::int,s[2]::int)>=40;end if;
 return false;
end $$;
create function inventory_private.material_flag() returns trigger language plpgsql security definer set search_path='' as $$
begin
 new.order_stock_watch:=inventory_private.watched(new.name) or exists(select 1 from public.stock_materials p where p.id=new.parent_id and inventory_private.watched(p.name));
 return new;
end $$;
create trigger stock_order_watch_flag before insert or update of name,parent_id on public.stock_materials for each row execute function inventory_private.material_flag();
update public.stock_materials set order_stock_watch=inventory_private.watched(name);
create function inventory_private.material(p_name text,p_workshop boolean default false) returns bigint language plpgsql security definer set search_path='' as $$
declare mid bigint;
begin
 select id into mid from public.stock_materials where lower(btrim(name))=lower(btrim(p_name)) and not archived order by id limit 1;
 if mid is null then insert into public.stock_materials(name,unit,pack_qty,is_active,in_workshop) values(p_name,'шт',1,true,p_workshop) returning id into mid;end if;
 return mid;
end $$;
create function inventory_private.norm(cid bigint,mid bigint) returns void language sql security definer set search_path='' as $$
 insert into public.stock_norms(catalog_id,material_id,qty,active,per_line) values(cid,mid,1,true,false) on conflict(catalog_id,material_id) do update set qty=1,active=true,per_line=false
$$;
-- Group existing colors without replacing their IDs or balances.
do $$declare parent bigint;
begin
 parent:=inventory_private.material('Бейдж');update public.stock_materials set var_colors=array['Белый','Золотой','Серебряный'] where id=parent;
 update public.stock_materials set parent_id=parent,var_color=case id when 144 then 'Золотой' when 145 then 'Серебряный' else 'Белый' end where id in(144,145,146);
 perform inventory_private.norm(52,parent);
 parent:=inventory_private.material('Шоппер',true);update public.stock_materials set var_colors=array['Белый','Черный'] where id=parent;
 update public.stock_materials set parent_id=parent,var_color=case id when 167 then 'Черный' else 'Белый' end where id in(167,168);
end $$;
-- Active duplicate frame receipts are consolidated by paired adjustments, preserving every old movement.
insert into inventory_private.aliases values(202,79),(203,80);
do $$declare r record;g uuid;
begin
 for r in select a.old_id,a.new_id,s.branch_id,sum(s.qty) qty from inventory_private.aliases a join public.stock_moves s on s.material_id=a.old_id and s.cancelled_at is null group by 1,2,3 having sum(s.qty)<>0 loop
  g:=gen_random_uuid();
  insert into public.stock_moves(material_id,branch_id,qty,kind,group_id,comment,person_name) values(r.old_id,r.branch_id,-r.qty,'inventory',g,'Объединение дубля материала, история сохранена','Администратор'),(r.new_id,r.branch_id,r.qty,'inventory',g,'Объединение дубля материала, история сохранена','Администратор');
 end loop;
 update public.stock_requests req set material_id=a.new_id from inventory_private.aliases a where req.material_id=a.old_id and req.status<>'bought';
 update public.purchase_catalog c set material_id=a.new_id from inventory_private.aliases a where c.material_id=a.old_id;
 update public.stock_materials set is_active=false,archived=true where id in(select old_id from inventory_private.aliases);
end $$;
-- All large frames are stored at Tukhachevskogo 26/4 (id 5), regardless of the selling branch.
update public.stock_materials set in_workshop=false,store_branch_id=5 where inventory_private.watched(name) and lower(name) ~ '^(фоторамк|рамк)';
-- Configure current and future catalogue positions. No sales prices are created or changed.
create function inventory_private.configure_catalog(p_id bigint) returns void language plpgsql security definer set search_path='' as $$
declare c public.sales_catalog;n text;mid bigint;part text[];dims text;label text;workshop boolean;
begin
 select * into c from public.sales_catalog where id=p_id and is_active;if not found then return;end if;
 n:=lower(replace(c.name,'ё','е'));
 if n ~ '^холст [0-9]' then
  for part in select regexp_matches(n,'([0-9]+)\s*[xх×]\s*([0-9]+)','g') loop
   mid:=inventory_private.material('Подрамник '||part[1]||'х'||part[2],true);perform inventory_private.norm(c.id,mid);
  end loop;return;
 elsif n ~ '^принт на шоппер|^шоппер' and n !~ 'клиент' then
  select id into mid from public.stock_materials where name='Шоппер' and not archived;perform inventory_private.norm(c.id,mid);return;
 elsif n ~ '^бейдж' then select id into mid from public.stock_materials where name='Бейдж' and not archived;
 elsif n ~ '^кружка белая' then mid:=5;
 elsif n ~ '^кружка хамелеон' then mid:=150;
 elsif n ~ '^брелок.фотоальбом' then mid:=147;
 elsif n ~ '^флипбук' then mid:=148;
 elsif n ~ '^принт на металле' then
  if c.id=81 then mid:=164;else mid:=inventory_private.material(c.name||' (заготовка)',true);end if;
 elsif n ~ '^(фото)?пазл' then
  if c.id=321 then mid:=165;else mid:=inventory_private.material(c.name||' (заготовка)',true);end if;
 elsif n ~ '^подушка' and n !~ 'штамп' then
  if c.id=322 then mid:=169;else mid:=inventory_private.material(c.name,true);end if;
 elsif n ~ '^пенокартон|^права на пенокартоне' then
  part:=regexp_match(n,'([0-9]+)\s*[xх×]\s*([0-9]+)');if part is null then return;end if;
  if part=array['30','42'] then mid:=149;else mid:=inventory_private.material('Пенокартон '||part[1]||'х'||part[2]);end if;
 elsif n ~ '^пластик.*пвх' then mid:=inventory_private.material(c.name);
 elsif n ~ '^(фоторамк|рамк)' and inventory_private.watched(c.name) then
  -- Existing color parents and frames keep their material links; only missing fixed items are added.
  if exists(select 1 from public.stock_norms r join public.stock_materials m on m.id=r.material_id where r.catalog_id=c.id and r.active and m.is_active and not m.archived) then return;end if;
  mid:=inventory_private.material(c.name);update public.stock_materials set in_workshop=false,store_branch_id=5 where id=mid;
 else return;
 end if;
 if mid is not null then perform inventory_private.norm(c.id,mid);end if;
end $$;
create function inventory_private.catalog_changed() returns trigger language plpgsql security definer set search_path='' as $$begin perform inventory_private.configure_catalog(new.id);return new;end $$;
create trigger stock_order_catalog_mapping after insert or update of name,is_active on public.sales_catalog for each row execute function inventory_private.catalog_changed();
do $$declare c record;begin for c in select id from public.sales_catalog where is_active loop perform inventory_private.configure_catalog(c.id);end loop;end $$;
-- Explicit physical counts supplied by the owner: 62 stretchers, not an added receipt.
do $$declare r record;mid bigint;bid bigint:=public.stock_workshop_id();balance numeric;g uuid:=gen_random_uuid();begin
 for r in select * from (values('60х80',3),('40х50',3),('60х90',3),('50х70',3),('40х60',19),('20х30',18),('80х120',2),('70х100',1),('50х60',3),('30х40',7)) x(size,qty) loop
  mid:=inventory_private.material('Подрамник '||r.size,true);
  select coalesce(sum(qty),0) into balance from public.stock_moves where material_id=mid and branch_id=bid and cancelled_at is null;
  if balance<>r.qty then insert into public.stock_moves(material_id,branch_id,qty,kind,group_id,counted,comment,person_name) values(mid,bid,r.qty-balance,'inventory',g,r.qty,'Фактические остатки подрамников по размерам от владельца 10.12.2026','Администратор');end if;
 end loop;
 select coalesce(sum(qty),0) into balance from public.stock_moves where material_id=225 and branch_id=bid and cancelled_at is null;
 if balance<>0 then insert into public.stock_moves(material_id,branch_id,qty,kind,group_id,counted,comment,person_name) values(225,bid,-balance,'inventory',g,0,'Заменено фактическими остатками подрамников по размерам, без двойного учёта','Администратор');end if;
 update public.stock_materials set is_active=false where id=225;
end $$;
-- Preserve existing deductions for everything else. Inactive selected duplicates must not be consumed twice.
do $$declare d text;begin
 d:=pg_get_functiondef('public.stock_redo_item(bigint)'::regprocedure);
 if position('and not m.no_track' in d)=0 then raise exception 'Unexpected stock deduction implementation';end if;
 d:=replace(d,'and not m.no_track','and not m.no_track and (not m.order_stock_watch or m.is_active)');
 d:=replace(d,'m.id=it.variant_material_id','m.id=coalesce((select a.new_id from inventory_private.aliases a where a.old_id=it.variant_material_id),it.variant_material_id)');execute d;
end $$;
-- Add flags and alias metadata to the existing, authorized stock state response.
do $$declare d text;begin d:=pg_get_functiondef('public.stock_state(integer)'::regprocedure);execute replace(d,'FUNCTION public.stock_state(','FUNCTION inventory_private.base_stock_state(');end $$;
create or replace function public.stock_state(p_days integer default 30) returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_set(s,'{materials}',coalesce((select jsonb_agg(x.item||jsonb_build_object('order_stock_watch',m.order_stock_watch) order by x.n) from jsonb_array_elements(s->'materials') with ordinality x(item,n) join public.stock_materials m on m.id=(x.item->>'id')::bigint),'[]'::jsonb))||jsonb_build_object('aliases',coalesce((select jsonb_object_agg(old_id,new_id) from inventory_private.aliases),'{}'::jsonb)) from (select inventory_private.base_stock_state(p_days) s) q
$$;
revoke all on all functions in schema inventory_private from public,anon,authenticated;
notify pgrst,'reload schema';
