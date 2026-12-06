-- Shared, admin-only toggle. Disabled by default; catalog and existing sale prices unchanged.
create table commerce_private.seasonal_pricing (
 singleton boolean primary key default true check(singleton),
 enabled boolean not null default false,
 changed_at timestamptz not null default now(),
 changed_by uuid
);
insert into commerce_private.seasonal_pricing(singleton) values(true);
alter table commerce_private.seasonal_pricing enable row level security;
revoke all on commerce_private.seasonal_pricing from public,anon,authenticated;
create policy no_client_access on commerce_private.seasonal_pricing for all to anon,authenticated using(false) with check(false);
create function commerce_private.seasonal_get() returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if not public.is_staff() and not public.is_admin() then raise exception 'Требуется вход сотрудника';end if;
 return (select jsonb_build_object('enabled',enabled,'percent',case when enabled then 30 else 0 end,'changed_at',changed_at) from commerce_private.seasonal_pricing where singleton);
end $$;
create function commerce_private.seasonal_set(p_enabled boolean) returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if not public.is_admin() then raise exception 'Доступно только администратору';end if;
 if p_enabled is null then raise exception 'Укажите состояние наценки';end if;
 update commerce_private.seasonal_pricing set enabled=p_enabled,changed_at=now(),changed_by=auth.uid() where singleton;
 return commerce_private.seasonal_get();
end $$;
create function public.sales_seasonal_pricing() returns jsonb language sql security invoker set search_path='' as $$ select commerce_private.seasonal_get() $$;
create function public.sales_set_seasonal_pricing(p_enabled boolean) returns jsonb language sql security invoker set search_path='' as $$ select commerce_private.seasonal_set(p_enabled) $$;
revoke all on function commerce_private.seasonal_get(),commerce_private.seasonal_set(boolean),public.sales_seasonal_pricing(),public.sales_set_seasonal_pricing(boolean) from public,anon;
grant execute on function commerce_private.seasonal_get(),commerce_private.seasonal_set(boolean),public.sales_seasonal_pricing(),public.sales_set_seasonal_pricing(boolean) to authenticated;
CREATE OR REPLACE FUNCTION commerce_private.calculate(p_rule jsonb, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare it jsonb;c public.sales_catalog;q numeric;price numeric;normal_price numeric;line numeric;gross numeric:=0;normal numeric:=0;eligible numeric:=0;discount numeric:=0;price_reduction numeric:=0;items jsonb:='[]';gift_left numeric;gift_qty numeric;gift_id bigint;gift_variant bigint;found_gift boolean:=false;is_eligible boolean;whole boolean:=false;total_qty numeric;t jsonb;seasonal numeric:=coalesce((p_rule->>'seasonal_percent')::numeric,(p_items->0->'_seasonal'->>'percent')::numeric,0);
begin
 if seasonal not in (0,30) then raise exception 'Некорректная наценка';end if;
 if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) not between 1 and 500 then raise exception 'Добавьте от 1 до 500 позиций';end if;
 gift_id:=(p_rule->>'gift_id')::bigint;gift_qty:=coalesce((p_rule->>'gift_qty')::numeric,1);gift_left:=case when p_rule->>'kind'='gift' then gift_qty else 0 end;
 -- Group duplicate gift rows so re-quoting a zero-priced gift never adds another gift.
 for it in select jsonb_build_object('catalog_id',(x->>'catalog_id')::bigint,'id',min(nullif(x->>'id','')::bigint),'variant_material_id',nullif(x->>'variant_material_id','')::bigint,'price_option_id',x->>'price_option_id','photo_count',x->>'photo_count','quantity',sum((x->>'quantity')::numeric)) from jsonb_array_elements(p_items) x group by (x->>'catalog_id')::bigint,nullif(x->>'variant_material_id','')::bigint,x->>'price_option_id',x->>'photo_count' order by (x->>'catalog_id')::bigint,nullif(x->>'variant_material_id','')::bigint nulls first loop
  select * into c from public.sales_catalog where id=(it->>'catalog_id')::bigint and is_active;
  if not found then raise exception 'Товар недоступен';end if;
  q:=(it->>'quantity')::numeric;
  if q is null or q<=0 or q>99999999 or q<>round(q,3) then raise exception 'Проверьте количество';end if;
  select sum((x->>'quantity')::numeric) into total_qty from jsonb_array_elements(p_items) x where (x->>'catalog_id')::bigint=c.id;
  if jsonb_array_length(c.price_options)>0 then c.price:=(commerce_private.price_option(c,it)->>'price')::numeric;end if;
  normal_price:=c.price;
  for t in select x from jsonb_array_elements(case when jsonb_array_length(c.price_options)>0 then '[]'::jsonb else coalesce(c.wholesale_prices,'[]') end) x where (x->>'min_qty')::numeric<=total_qty order by (x->>'min_qty')::numeric desc limit 1 loop normal_price:=(t->>'price')::numeric;end loop;
  if seasonal=30 then normal_price:=round(normal_price*1.3);c.price:=round(c.price*1.3);end if;
  normal:=normal+round(q*normal_price,2);
  is_eligible:=p_rule->>'kind' in('percent','amount') or(p_rule->>'kind'='products' and (p_rule->'product_ids') @> to_jsonb(array[c.id]));
  whole:=whole or (is_eligible and coalesce((p_rule->>'retail_only')::boolean,true) and normal_price<>c.price);
  price:=case when is_eligible and coalesce((p_rule->>'retail_only')::boolean,true) then c.price else normal_price end;
  if p_rule->>'kind'='gift' and c.id=gift_id and gift_left>0 then
   found_gift:=true;gift_variant:=nullif(it->>'variant_material_id','')::bigint;line:=least(q,gift_left);gift_left:=gift_left-line;q:=q-line;
   items:=items||jsonb_build_array(it||jsonb_build_object('quantity',line,'unit_price',0,'gift',true));
  end if;
  if q>0 then
   if p_rule->>'kind'='products' and is_eligible then price_reduction:=price_reduction+round(q*price,2)-round(q*round(price*(1-(p_rule->>'value')::numeric/100),2),2);price:=round(price*(1-(p_rule->>'value')::numeric/100),2);end if;
   line:=round(q*price,2);gross:=gross+line;
   if p_rule->>'kind' in('percent','amount') or (p_rule->>'kind'='products' and (p_rule->'product_ids') @> to_jsonb(array[c.id])) then eligible:=eligible+case when p_rule->>'kind'='products' then q else line end;end if;
   items:=items||jsonb_build_array(it||jsonb_build_object('quantity',q,'unit_price',price));
  end if;
 end loop;
 if p_rule->>'kind'='gift' and gift_left>0 then
  select * into c from public.sales_catalog where id=gift_id and is_active;
  if not found then raise exception 'Подарок недоступен';end if;
  if gift_variant is null and exists(select 1 from public.stock_materials where variant_catalog_id=c.id and not archived) then raise exception 'Добавьте подарок в продажу и выберите его размер и цвет';end if;
  items:=items||jsonb_build_array(jsonb_build_object('id',null,'catalog_id',gift_id,'variant_material_id',gift_variant,'quantity',gift_left,'unit_price',0,'gift',true));
 end if;
 if p_rule->>'kind'='percent' then discount:=round(eligible*(p_rule->>'value')::numeric/100,2);
 elsif p_rule->>'kind'='amount' then discount:=least(gross,round((p_rule->>'value')::numeric,2));end if;
 if p_rule->>'kind'<>'gift' and eligible<=0 then raise exception 'В продаже нет товаров, подходящих под промокод';end if;
 return jsonb_build_object('seasonal_percent',seasonal,'items',items,'gross',gross,'discount',discount+price_reduction,'discount_percent',case when gross>0 then discount*100/gross else 0 end,'total',gross-discount,'normal_total',normal,'wholesale',whole,'code',p_rule->>'code','title',p_rule->>'title','version',p_rule->'version');
end $function$
;
-- Preserve the captured rate for edits to existing promo sales, even after disabling.
create function commerce_private.seasonal_redemption_snapshot() returns trigger language plpgsql set search_path='' as $$
begin
 new.rule:=new.rule||jsonb_build_object('seasonal_percent',coalesce((new.quote->>'seasonal_percent')::numeric,0));
 return new;
end $$;
revoke all on function commerce_private.seasonal_redemption_snapshot() from public,anon,authenticated;
create trigger seasonal_redemption_snapshot before insert on commerce_private.redemptions for each row execute function commerce_private.seasonal_redemption_snapshot();

