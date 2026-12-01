create or replace function commerce_private.item_total(it jsonb, qty numeric, price numeric) returns numeric language plpgsql immutable set search_path='' as $total$
declare amount numeric;begin
 if it->>'manual_line_total' is null then return round(qty*price,2);end if;
 amount:=(it->>'manual_line_total')::numeric;
 if amount<0 or amount>99999999 or amount<>round(amount,2) then raise exception 'Укажите корректную сумму позиции';end if;
 return amount;
end $total$;
revoke all on function commerce_private.item_total(jsonb,numeric,numeric) from public,anon,authenticated;
CREATE OR REPLACE FUNCTION commerce_private.checkout_base(p_shift_id bigint, p_employee_id bigint, p_payment_method text, p_comment text, p_items jsonb, p_loyalty_customer_id uuid DEFAULT NULL::uuid, p_loyalty_points numeric DEFAULT 0, p_loyalty_name text DEFAULT NULL::text, p_loyalty_phone text DEFAULT NULL::text, p_loyalty_comment text DEFAULT NULL::text, p_order_number bigint DEFAULT NULL::bigint, p_discount_percent numeric DEFAULT 0, p_payments jsonb DEFAULT '[]'::jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_shift public.sales_shifts%rowtype;
  v_sale_id bigint;
  v_order bigint;
  v_gross numeric(12,2):=0;
  v_discount numeric(12,2):=0;
  v_after_discount numeric(12,2):=0;
  v_total numeric(12,2):=0;
  v_points numeric(12,2):=round(coalesce(p_loyalty_points,0),2);
  v_item jsonb; v_pay jsonb; v_catalog public.sales_catalog%rowtype;
  v_qty numeric(12,3); v_price numeric(12,2); v_line numeric(12,2);
  v_pay_sum numeric(12,2):=0; v_customer_id uuid:=p_loyalty_customer_id;
  v_min bigint;
  v_forced bigint:=nullif(current_setting('polaroid.pickup_order',true),'')::bigint;
begin
  select * into v_shift from public.sales_shifts where id=p_shift_id and (status='open' or current_setting('polaroid.offline_sync',true)='1') for update;
  if not found then raise exception 'Смена не найдена или уже закрыта'; end if;
  if not exists(select 1 from public.sales_shift_employees where shift_id=p_shift_id and employee_id=p_employee_id) then raise exception 'Сотрудник не подключён к этой смене'; end if;
  if p_payment_method not in ('cash','card','qr','link','bank_account','transfer','split') then raise exception 'Выберите способ оплаты'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Добавьте хотя бы одну позицию'; end if;
  if coalesce(p_discount_percent,0)<0 or coalesce(p_discount_percent,0)>100 then raise exception 'Скидка должна быть от 0 до 100%%'; end if;

  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_catalog from public.sales_catalog where id=(v_item->>'catalog_id')::bigint and is_active=true;
    if not found then raise exception 'Товар или услуга не найдены'; end if;
    perform commerce_private.price_option(v_catalog,v_item);
    v_qty:=coalesce((v_item->>'quantity')::numeric,0); v_price:=coalesce((v_item->>'unit_price')::numeric,v_catalog.price);
    if v_qty<=0 or v_price<0 then raise exception 'Некорректное количество или цена'; end if;
    v_line:=commerce_private.item_total(v_item,v_qty,v_price); v_gross:=v_gross+v_line;
  end loop;
  v_discount:=round(v_gross*coalesce(p_discount_percent,0)/100,2);
  v_after_discount:=round(v_gross-v_discount,2);
  if v_points<0 or v_points>round(v_after_discount*0.30,2) then raise exception 'Баллами можно оплатить не более 30%% после скидки'; end if;
  if v_points>0 then
    if v_customer_id is null then raise exception 'Выберите клиента клубной карты'; end if;
    perform public.loyalty_redeem(v_customer_id,v_after_discount,v_points,'Списание баллов при продаже');
  end if;
  v_total:=round(v_after_discount-v_points,2);

  if p_payment_method='split' then
    if jsonb_typeof(p_payments)<>'array' or jsonb_array_length(p_payments)<2 then raise exception 'Для раздельной оплаты добавьте минимум два способа оплаты'; end if;
    for v_pay in select * from jsonb_array_elements(p_payments) loop
      if (v_pay->>'method') not in ('cash','card','qr','link','bank_account','transfer') then raise exception 'Некорректный способ в раздельной оплате'; end if;
      if coalesce((v_pay->>'amount')::numeric,0)<=0 then raise exception 'Сумма каждого способа оплаты должна быть больше 0'; end if;
      v_pay_sum:=v_pay_sum+round((v_pay->>'amount')::numeric,2);
    end loop;
  else
    v_pay_sum:=v_total;
  end if;
  if round(v_pay_sum,2)<>round(v_total,2) then raise exception 'Сумма способов оплаты должна быть ровно %',v_total; end if;

  insert into public.sales_branch_order_counters(branch_id,next_number) values(v_shift.branch_id,1000) on conflict(branch_id) do nothing;
  select next_number into v_min from public.sales_branch_order_counters where branch_id=v_shift.branch_id for update;
  if v_forced is not null and v_forced=p_order_number
     and not exists(select 1 from public.sales s where s.branch_id=v_shift.branch_id and s.order_number=v_forced) then
    v_order:=v_forced;
  else
    select greatest(v_min, coalesce(max(s.order_number)+1,v_min)) into v_min
    from public.sales s where s.branch_id=v_shift.branch_id;
    v_order:=case when p_order_number is null or p_order_number<v_min then v_min else p_order_number end;
    while exists(select 1 from public.sales s where s.branch_id=v_shift.branch_id and s.order_number=v_order)
       or exists(select 1 from public.pickup_orders o where o.branch_id=v_shift.branch_id and o.order_number=v_order and o.status='pending') loop
      v_order:=v_order+1;
    end loop;
  end if;

  perform set_config('workflow.creator_person',coalesce((select person_id::text from public.sales_employees where id=p_employee_id),''),true);
  if v_gross>0 and v_customer_id is null and nullif(trim(coalesce(p_loyalty_phone,'')),'') is not null then
    select x.customer_id into v_customer_id from public.loyalty_add_purchase(trim(p_loyalty_name),trim(p_loyalty_phone),v_gross,nullif(trim(coalesce(p_loyalty_comment,'')),'')) x limit 1;
  elsif v_gross>0 and v_customer_id is not null then
    select x.customer_id into v_customer_id from public.loyalty_customers c cross join lateral public.loyalty_add_purchase(c.name,c.phone,v_gross,nullif(trim(coalesce(p_loyalty_comment,'')),'')) x where c.id=v_customer_id;
  end if;

  insert into public.sales(order_number,shift_id,branch_id,employee_id,payment_method,total,gross_total,discount_percent,discount_amount,loyalty_points_used,loyalty_customer_id,comment,receipt_issued,payment_status,paid_at)
  values(v_order,v_shift.id,v_shift.branch_id,p_employee_id,p_payment_method,v_total,v_gross,coalesce(p_discount_percent,0),v_discount,v_points,v_customer_id,nullif(trim(coalesce(p_comment,'')),''),case when p_payment_method='link' then null else true end,case when p_payment_method='link' then 'pending' else 'paid' end,case when p_payment_method='link' then null else now() end)
  returning id into v_sale_id;

  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_catalog from public.sales_catalog where id=(v_item->>'catalog_id')::bigint;
    v_qty:=(v_item->>'quantity')::numeric; v_price:=(v_item->>'unit_price')::numeric; v_line:=commerce_private.item_total(v_item,v_qty,v_price);
    insert into public.sale_items(sale_id,catalog_id,item_type,item_name,quantity,unit_price,line_total,cost_price,cost_total,price_option,variant_material_id)
    values(v_sale_id,v_catalog.id,v_catalog.item_type,v_catalog.name||coalesce(' — '||(commerce_private.price_option(v_catalog,v_item)->>'name'),''),v_qty,v_price,v_line,v_catalog.cost_price,round(coalesce(v_catalog.cost_price,0)*v_qty,2),commerce_private.price_option(v_catalog,v_item),
      (select m.id from public.stock_materials m where m.id=nullif(v_item->>'variant_material_id','')::bigint and (m.variant_catalog_id=v_catalog.id or exists(select 1 from public.stock_norms n where n.material_id=m.parent_id and n.catalog_id=v_catalog.id and n.active))));
  end loop;
  if p_payment_method='split' then
    for v_pay in select * from jsonb_array_elements(p_payments) loop
      insert into public.sale_payments(sale_id,payment_method,amount) values(v_sale_id,(v_pay->>'method'),round((v_pay->>'amount')::numeric,2));
    end loop;
  elsif v_total>0 then
    insert into public.sale_payments(sale_id,payment_method,amount) values(v_sale_id,p_payment_method,v_total);
  end if;
  update public.sales_branch_order_counters set next_number=greatest(next_number,v_order+1),updated_at=now() where branch_id=v_shift.branch_id;
  return v_order;
end; $function$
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
    v_line:=commerce_private.item_total(v_item,v_qty,v_price); v_gross:=v_gross+v_line;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('catalog_id',v_cat.id,'name',v_cat.name||coalesce(' — '||(commerce_private.price_option(v_cat,v_item)->>'name'),''),'price_option_id',v_item->>'price_option_id','photo_count',v_item->'photo_count','price_option',commerce_private.price_option(v_cat,v_item),'item_type',v_cat.item_type,'quantity',v_qty,'unit_price',v_price,'line_total',v_line,'manual_line_total',v_item->'manual_line_total','variant_material_id',v_item->'variant_material_id'));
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
CREATE OR REPLACE FUNCTION commerce_private.edit_sale(p_sale_id bigint, p_shift_id bigint, p_expected_version integer, p_items jsonb, p_discount_percent numeric, p_loyalty_points numeric, p_payment_method text, p_payments jsonb, p_comment text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
<<edit_values>>
declare s public.sales;before jsonb;it jsonb;pay jsonb;c public.sales_catalog;old_it public.sale_items;new_id bigint;gross numeric:=0;discount numeric;after_discount numeric;points numeric:=round(coalesce(p_loyalty_points,0),2);total numeric;pay_sum numeric:=0;qty numeric;price numeric;balance numeric;old_debt public.customer_debts;due numeric:=0;route bigint;v_variant bigint;earned_delta numeric;available timestamptz;report_shift bigint;edit_ack jsonb:=p_items->0->'_checkout'->'ack';redemption commerce_private.redemptions;promo_quote jsonb;
begin
 s:=commerce_private.actor(p_sale_id,p_shift_id);
 if s.status<>'completed' or (s.created_at at time zone 'Europe/Moscow')::date<>(now() at time zone 'Europe/Moscow')::date then raise exception 'Редактируются только действующие продажи за сегодня';end if;
 if exists(select 1 from public.sales_returns where sale_id=s.id) then raise exception 'У продажи уже есть возврат. Сначала проверьте возвраты';end if;
 select * into redemption from commerce_private.redemptions where sale_id=s.id for update;
 if redemption.id is not null then
  if p_loyalty_points<>0 then raise exception 'Промокод нельзя совмещать со списанием баллов';end if;
  promo_quote:=commerce_private.calculate(redemption.rule,p_items);
  p_items:=promo_quote->'items';p_discount_percent:=(promo_quote->>'discount_percent')::numeric;
 end if;
 perform commerce_private.check_ack(p_items,edit_ack);
 if s.edit_version is distinct from p_expected_version then raise sqlstate 'PT409' using message='Продажа уже изменена другим сотрудником. Откройте её заново';end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items) not between 1 and 500 then raise exception 'Добавьте от 1 до 500 позиций';end if;
 if p_discount_percent is null or p_discount_percent not between 0 and 100 then raise exception 'Скидка должна быть от 0 до 100%%';end if;
 if length(coalesce(p_comment,''))>4000 then raise exception 'Комментарий — не более 4000 символов';end if;
 if p_payment_method not in('cash','card','qr','link','bank_account','transfer','split') or p_payment_method is null then raise exception 'Выберите способ оплаты';end if;
 before:=commerce_private.snapshot(s.id);
 for it in select * from jsonb_array_elements(p_items) loop
  select * into old_it from public.sale_items where id=(it->>'id')::bigint and sale_id=s.id;
  select * into c from public.sales_catalog where id=(it->>'catalog_id')::bigint;
  if c.id is null and (old_it.id is null or old_it.catalog_id is not null) then raise exception 'Товар не найден';end if;
  if c.id is not null and not c.is_active and not exists(select 1 from public.sale_items where sale_id=s.id and catalog_id=c.id) then raise exception 'Товар снят с продажи: %',c.name;end if;
  perform commerce_private.price_option(c,it);
  qty:=(it->>'quantity')::numeric;price:=(it->>'unit_price')::numeric;
  if qty is null or qty<=0 or qty>99999999 or qty<>round(qty,3) or price is null or price<0 or price>99999999 or price<>round(price,2) then raise exception 'Проверьте количество и цену';end if;
  if coalesce(to_jsonb(c)->>'unit','pcs')='pcs' and qty<>trunc(qty) then raise exception 'Количество штучного товара должно быть целым';end if;
  v_variant:=nullif(it->>'variant_material_id','')::bigint;
  if v_variant is not null and not exists(select 1 from public.stock_materials m where m.id=v_variant and (m.variant_catalog_id=c.id or exists(select 1 from public.stock_norms n where n.material_id=m.parent_id and n.catalog_id=c.id and n.active))) then raise exception 'Вариант не относится к выбранному товару';end if;
  if v_variant is null and exists(select 1 from public.stock_materials where variant_catalog_id=c.id and not archived) then raise exception 'Выберите размер и цвет товара';end if;
  gross:=gross+commerce_private.item_total(it,qty,price);
 end loop;
 discount:=round(gross*p_discount_percent/100,2);after_discount:=gross-discount;
 if points<0 or points>round(after_discount*.3,2) then raise exception 'Баллами можно списать не более 30%% после скидки';end if;
 if s.loyalty_customer_id is null and points<>0 then raise exception 'К продаже не привязана клубная карта';end if;
 if s.loyalty_customer_id is not null then
  perform 1 from public.loyalty_customers where id=s.loyalty_customer_id for update;
  select coalesce(sum(t.points),0) into balance from public.loyalty_transactions t where t.customer_id=s.loyalty_customer_id and available_at<=now();
  if points>balance+s.loyalty_points_used then raise exception 'Недостаточно баллов клиента';end if;
 end if;
 total:=round(after_discount-points,2);
 if p_payment_method='split' then
  if jsonb_typeof(p_payments)<>'array' or jsonb_array_length(p_payments)<2 then raise exception 'Укажите минимум два способа оплаты';end if;
  for pay in select * from jsonb_array_elements(p_payments) loop
   if pay->>'method' not in('cash','card','qr','link','bank_account','transfer') or pay->>'method' is null or (pay->>'amount')::numeric<=0 or (pay->>'amount')::numeric<>round((pay->>'amount')::numeric,2) then raise exception 'Проверьте раздельную оплату';end if;
   pay_sum:=pay_sum+(pay->>'amount')::numeric;if pay->>'method'='bank_account' then due:=due+(pay->>'amount')::numeric;end if;
  end loop;
  if pay_sum<>total then raise exception 'Сумма способов оплаты не равна итогу продажи';end if;
 else p_payments:=case when total>0 then jsonb_build_array(jsonb_build_object('method',p_payment_method,'amount',total)) else '[]'::jsonb end;if p_payment_method='bank_account' then due:=total;end if;end if;
 select * into old_debt from public.customer_debts where sale_id=s.id for update;
 if old_debt.paid_at is not null and due<>old_debt.amount then raise exception 'Долг этой продажи уже погашен. Сумму оплаты по расчётному счёту нужно корректировать отдельно';end if;
 -- Save item history and cancel its old stock usage, retaining the ledger itself.
 update public.stock_moves set cancelled_at=coalesce(cancelled_at,now()),sale_item_id=null where sale_id=s.id and sale_item_id is not null;
 delete from public.sale_items where sale_id=s.id;
 update public.sales set gross_total=gross,discount_percent=p_discount_percent,discount_amount=discount,loyalty_points_used=points,total=edit_values.total,payment_method=p_payment_method,comment=nullif(trim(p_comment),''),
  receipt_issued=case when p_payment_method='link' then case when s.payment_method='link' then s.receipt_issued end else true end,
  payment_status=case when p_payment_method='link' then case when s.payment_method='link' then s.payment_status else 'pending' end else 'paid' end,
  paid_at=case when p_payment_method='link' then case when s.payment_method='link' then s.paid_at end else coalesce(s.paid_at,now()) end,edit_version=edit_version+1 where id=s.id;
 for it in select * from jsonb_array_elements(p_items) loop
  select * into c from public.sales_catalog where id=(it->>'catalog_id')::bigint;
  select * into old_it from jsonb_populate_recordset(null::public.sale_items,before->'items') where id=(it->>'id')::bigint;
  qty:=(it->>'quantity')::numeric;price:=(it->>'unit_price')::numeric;
  insert into public.sale_items(sale_id,catalog_id,item_type,item_name,quantity,unit_price,line_total,cost_price,cost_total,price_option,variant_material_id)
  values(s.id,c.id,coalesce(c.item_type,old_it.item_type),coalesce(c.name,old_it.item_name)||coalesce(' — '||(commerce_private.price_option(c,it)->>'name'),''),qty,price,commerce_private.item_total(it,qty,price),case when c.id is not distinct from old_it.catalog_id then old_it.cost_price else c.cost_price end,
   round(coalesce(case when c.id is not distinct from old_it.catalog_id then old_it.cost_price else c.cost_price end,0)*qty,2),commerce_private.price_option(c,it),nullif(it->>'variant_material_id','')::bigint) returning id into new_id;
  perform public.stock_redo_item(new_id);
  if old_it.catalog_id is not distinct from c.id then
   select x.branch_id into route from jsonb_populate_recordset(null::public.stock_moves,before->'stock') x join public.stock_materials m on m.id=x.material_id where x.sale_item_id=old_it.id and not m.in_workshop and m.store_branch_id is null order by x.id limit 1;
   if route is not null then update public.stock_moves sm set branch_id=route from public.stock_materials m where sm.sale_item_id=new_id and sm.cancelled_at is null and m.id=sm.material_id and not m.in_workshop and m.store_branch_id is null;end if;
  end if;
 end loop;
 perform public.stock_sale_extra(s.id);
 -- Rebuild the payment split and its debt together, never leaving a partially edited sale.
 delete from public.customer_debts where sale_id=s.id;delete from public.sale_payments where sale_id=s.id;
 for pay in select * from jsonb_array_elements(p_payments) loop
  insert into public.sale_payments(sale_id,payment_method,amount) values(s.id,pay->>'method',(pay->>'amount')::numeric);
 end loop;
 if old_debt.paid_at is not null then update public.customer_debts set paid_at=old_debt.paid_at where sale_id=s.id;end if;
 if s.loyalty_customer_id is not null then
  if s.loyalty_points_used<>points then insert into public.loyalty_transactions(customer_id,transaction_type,order_amount,points,comment,available_at) values(s.loyalty_customer_id,'adjustment',after_discount,s.loyalty_points_used-points,'Изменение списания в продаже №'||s.order_number,now());end if;
  earned_delta:=round(gross*.05,2)-round(coalesce(s.gross_total,s.total+s.loyalty_points_used)*.05,2);
  if earned_delta<>0 then
   select min(t.available_at) into available from public.loyalty_transactions t where t.customer_id=s.loyalty_customer_id and t.transaction_type='purchase' and t.created_at between s.created_at-interval '1 minute' and s.created_at+interval '1 minute' and t.order_amount=s.gross_total;
   insert into public.loyalty_transactions(customer_id,transaction_type,order_amount,points,comment,available_at) values(s.loyalty_customer_id,'adjustment',gross,earned_delta,'Корректировка начисления в продаже №'||s.order_number,coalesce(available,now()+interval '24 hours'));
  end if;
 end if;
 -- Already transferred automatic reports must follow the corrected figures. Manual cells stay untouched.
 select rf.shift_id into report_shift from public.report_fills rf where rf.branch_id=s.branch_id and rf.day=(select (started_at at time zone 'Europe/Moscow')::date from public.sales_shifts where id=s.shift_id) and rf.mode='auto' order by rf.updated_at desc limit 1;
 if redemption.id is not null then update commerce_private.redemptions set quote=promo_quote where id=redemption.id;end if;
 if report_shift is not null then perform public.report_fill_shift(report_shift,'auto');end if;
 insert into commerce_private.sale_edits(sale_id,actor,kind,before_state,after_state) values(s.id,auth.uid(),'edit',before,commerce_private.snapshot(s.id));
 return jsonb_build_object('ok',true,'version',s.edit_version+1);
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
    v_line:=commerce_private.item_total(v_item,v_qty,v_price); v_gross:=v_gross+v_line;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('catalog_id',v_cat.id,'name',v_cat.name||coalesce(' — '||(commerce_private.price_option(v_cat,v_item)->>'name'),''),'price_option_id',v_item->>'price_option_id','photo_count',v_item->'photo_count','price_option',commerce_private.price_option(v_cat,v_item),'item_type',v_cat.item_type,'quantity',v_qty,'unit_price',v_price,'line_total',v_line,'manual_line_total',v_item->'manual_line_total','variant_material_id',v_item->'variant_material_id'));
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
notify pgrst,'reload schema';
