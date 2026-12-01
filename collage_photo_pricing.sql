CREATE OR REPLACE FUNCTION commerce_private.price_option(c sales_catalog, it jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare o jsonb;t jsonb;n numeric;begin
 if jsonb_array_length(c.price_options)=0 then return null;end if;
 select value into o from jsonb_array_elements(c.price_options) where value->>'id'=it->>'price_option_id';
 if o is null then raise exception 'Выберите вариант товара «%»',c.name;end if;
 if jsonb_typeof(o->'photo_tiers')='array' and jsonb_array_length(o->'photo_tiers')>0 then
 n:=nullif(it->>'photo_count','')::numeric;
 if n is null or n<1 or n<>trunc(n) or n>1000000 then raise exception 'Введите целое количество фото от 1 до 1000000';end if;
 select value into t from jsonb_array_elements(o->'photo_tiers') where (value->>'max_photos') is null or n<=(value->>'max_photos')::numeric order by (value->>'max_photos')::numeric nulls last limit 1;
 if t is null then raise exception 'Нет тарифа для указанного количества фото';end if;
 o:=o||jsonb_build_object('name',(o->>'name')||' ('||n::bigint||' фото)','price',(t->>'price')::numeric,'photo_count',n);
 end if;
 return o;
end $function$
;
CREATE OR REPLACE FUNCTION public.sales_hold_pickup(p_shift_id bigint, p_employee_id bigint, p_items jsonb, p_discount_percent numeric DEFAULT 0, p_comment text DEFAULT NULL::text, p_order_number bigint DEFAULT NULL::bigint, p_customer_id uuid DEFAULT NULL::uuid, p_client_name text DEFAULT NULL::text, p_client_phone text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_shift public.sales_shifts%rowtype; v_item jsonb; v_cat public.sales_catalog%rowtype;
  v_qty numeric(12,3); v_price numeric(12,2); v_line numeric(12,2); v_gross numeric(12,2):=0; v_total numeric(12,2);
  v_items jsonb:='[]'::jsonb; v_min bigint; v_order bigint;
begin
  select * into v_shift from public.sales_shifts where id=p_shift_id and status='open' for update;
  if not found then raise exception 'Смена не найдена или уже закрыта'; end if;
  if not exists(select 1 from public.sales_shift_employees where shift_id=p_shift_id and employee_id=p_employee_id) then raise exception 'Сотрудник не подключён к этой смене'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Добавьте хотя бы одну позицию'; end if;
  if coalesce(p_discount_percent,0)<0 or coalesce(p_discount_percent,0)>100 then raise exception 'Скидка должна быть от 0 до 100%%'; end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_cat from public.sales_catalog where id=(v_item->>'catalog_id')::bigint and is_active=true;
    if not found then raise exception 'Товар или услуга не найдены'; end if;
    perform commerce_private.price_option(v_cat,v_item);
    v_qty:=coalesce((v_item->>'quantity')::numeric,0); v_price:=coalesce((v_item->>'unit_price')::numeric,v_cat.price);
    if v_qty<=0 or v_price<0 then raise exception 'Некорректное количество или цена'; end if;
    v_line:=round(v_qty*v_price,2); v_gross:=v_gross+v_line;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('catalog_id',v_cat.id,'name',v_cat.name||coalesce(' — '||(commerce_private.price_option(v_cat,v_item)->>'name'),''),'price_option_id',v_item->>'price_option_id','photo_count',v_item->'photo_count','price_option',commerce_private.price_option(v_cat,v_item),'item_type',v_cat.item_type,'quantity',v_qty,'unit_price',v_price,'line_total',v_line,'variant_material_id',v_item->'variant_material_id'));
  end loop;
  v_total:=round(v_gross-round(v_gross*coalesce(p_discount_percent,0)/100,2),2);
  insert into public.sales_branch_order_counters(branch_id,next_number) values(v_shift.branch_id,1000) on conflict(branch_id) do nothing;
  select next_number into v_min from public.sales_branch_order_counters where branch_id=v_shift.branch_id for update;
  select greatest(v_min, coalesce(max(s.order_number)+1,v_min)) into v_min from public.sales s where s.branch_id=v_shift.branch_id;
  v_order:=case when p_order_number is null or p_order_number<v_min then v_min else p_order_number end;
  while exists(select 1 from public.sales s where s.branch_id=v_shift.branch_id and s.order_number=v_order)
     or exists(select 1 from public.pickup_orders o where o.branch_id=v_shift.branch_id and o.order_number=v_order and o.status='pending') loop
    v_order:=v_order+1;
  end loop;
  update public.sales_branch_order_counters set next_number=greatest(next_number,v_order+1),updated_at=now() where branch_id=v_shift.branch_id;
  insert into public.pickup_orders(branch_id,shift_id,employee_id,order_number,items,gross_total,discount_percent,total,customer_id,client_name,client_phone,comment)
  values(v_shift.branch_id,v_shift.id,p_employee_id,v_order,v_items,v_gross,coalesce(p_discount_percent,0),v_total,p_customer_id,
    nullif(trim(coalesce(p_client_name,'')),''),nullif(trim(coalesce(p_client_phone,'')),''),nullif(trim(coalesce(p_comment,'')),''));
  return v_order;
end $function$
;
CREATE OR REPLACE FUNCTION commerce_private.calculate(p_rule jsonb, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare it jsonb;c public.sales_catalog;q numeric;price numeric;normal_price numeric;line numeric;gross numeric:=0;normal numeric:=0;eligible numeric:=0;discount numeric:=0;price_reduction numeric:=0;items jsonb:='[]';gift_left numeric;gift_qty numeric;gift_id bigint;gift_variant bigint;found_gift boolean:=false;is_eligible boolean;whole boolean:=false;total_qty numeric;t jsonb;
begin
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
 return jsonb_build_object('items',items,'gross',gross,'discount',discount+price_reduction,'discount_percent',case when gross>0 then discount*100/gross else 0 end,'total',gross-discount,'normal_total',normal,'wholesale',whole,'code',p_rule->>'code','title',p_rule->>'title','version',p_rule->'version');
end $function$
;
CREATE OR REPLACE FUNCTION public.sales_update_pickup(p_pickup_id bigint, p_shift_id bigint, p_employee_id bigint, p_items jsonb, p_discount_percent numeric DEFAULT 0, p_comment text DEFAULT NULL::text, p_customer_id uuid DEFAULT NULL::uuid, p_client_name text DEFAULT NULL::text, p_client_phone text DEFAULT NULL::text, p_client_order_ref text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_shift public.sales_shifts%rowtype; v_item jsonb; v_cat public.sales_catalog%rowtype;
  v_qty numeric(12,3); v_price numeric(12,2); v_line numeric(12,2); v_gross numeric(12,2):=0; v_total numeric(12,2);
  v_o public.pickup_orders%rowtype; v_items jsonb:='[]'::jsonb; v_min bigint; v_order bigint;
begin
  if not public.is_staff() then raise exception 'Требуется вход сотрудника'; end if;
  select * into v_shift from public.sales_shifts where id=p_shift_id and status='open' for update;
  if not found then raise exception 'Смена не найдена или уже закрыта'; end if;
  if not exists(select 1 from public.sales_shift_employees where shift_id=p_shift_id and employee_id=p_employee_id) then raise exception 'Сотрудник не подключён к этой смене'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Добавьте хотя бы одну позицию'; end if;
  if coalesce(p_discount_percent,0)<0 or coalesce(p_discount_percent,0)>100 then raise exception 'Скидка должна быть от 0 до 100%%'; end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_cat from public.sales_catalog where id=(v_item->>'catalog_id')::bigint and is_active=true;
    if not found then raise exception 'Товар или услуга не найдены'; end if;
    perform commerce_private.price_option(v_cat,v_item);
    v_qty:=coalesce((v_item->>'quantity')::numeric,0); v_price:=coalesce((v_item->>'unit_price')::numeric,v_cat.price);
    if v_qty<=0 or v_price<0 then raise exception 'Некорректное количество или цена'; end if;
    v_line:=round(v_qty*v_price,2); v_gross:=v_gross+v_line;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('catalog_id',v_cat.id,'name',v_cat.name||coalesce(' — '||(commerce_private.price_option(v_cat,v_item)->>'name'),''),'price_option_id',v_item->>'price_option_id','photo_count',v_item->'photo_count','price_option',commerce_private.price_option(v_cat,v_item),'item_type',v_cat.item_type,'quantity',v_qty,'unit_price',v_price,'line_total',v_line,'variant_material_id',v_item->'variant_material_id'));
  end loop;
  v_total:=round(v_gross-round(v_gross*coalesce(p_discount_percent,0)/100,2),2);
  select * into v_o from public.pickup_orders where id=p_pickup_id for update;
  if not found or v_o.status<>'pending' then raise exception 'Заказ уже оплачен или отменён'; end if;
  update public.pickup_orders set items=v_items,gross_total=v_gross,discount_percent=coalesce(p_discount_percent,0),total=v_total,
    comment=nullif(trim(coalesce(p_comment,'')),''),
    customer_id=coalesce(p_customer_id,v_o.customer_id),
    client_name=coalesce(nullif(trim(p_client_name),''),v_o.client_name),
    client_phone=coalesce(nullif(trim(p_client_phone),''),v_o.client_phone),
    client_order_ref=nullif(trim(coalesce(p_client_order_ref,'')),'')
  where id=p_pickup_id;
  return v_o.order_number;
end $function$
;
update public.sales_catalog c set price_options=(select jsonb_agg(case when lower(trim(o->>'name'))='ручной' then o||jsonb_build_object('photo_tiers','[{"max_photos":5,"price":150},{"max_photos":10,"price":200},{"max_photos":20,"price":350},{"max_photos":30,"price":500},{"max_photos":null,"price":1000}]'::jsonb) else o end order by n) from jsonb_array_elements(c.price_options) with ordinality as x(o,n)) where c.name='Коллаж (готовые макеты)';
notify pgrst,'reload schema';
