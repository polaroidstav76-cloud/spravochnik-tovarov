begin;
do $test$
declare a uuid;b bigint:=-9026120202;c bigint:=-9026120202;ord bigint;sid bigint;p jsonb;pid bigint;failed boolean;
begin
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;perform set_config('request.jwt.claim.sub',a::text,true);
 insert into public.sales_branches(id,name) values(b,'__rollback_manual__');insert into public.sales_people(id,name) values(b,'__rollback_manual__');insert into public.sales_employees(id,branch_id,person_id,name) values(b,b,b,'__rollback_manual__');insert into public.sales_shifts(id,branch_id,employee_id) values(b,b,b);insert into public.sales_shift_employees(shift_id,employee_id) values(b,b);
 insert into public.sales_catalog(id,name,item_type,price) values(c,'TEST manual amount','service',50);
 p:=jsonb_build_array(jsonb_build_object('catalog_id',c,'quantity',3,'unit_price',33.33,'manual_line_total',100));
 ord:=public.sales_create_sale(b,b,'cash',null,p);
 select id into sid from public.sales where branch_id=b and order_number=ord;
 if (select total from public.sales where id=sid)<>100 or (select line_total from public.sale_items where sale_id=sid)<>100 then raise exception 'Manual sum not exact';end if;
 ord:=public.sales_hold_pickup(b,b,p,0,null,null,null,'TEST',null);select id into pid from public.pickup_orders where branch_id=b and order_number=ord;
 if (select total from public.pickup_orders where id=pid)<>100 or (select items->0->>'manual_line_total' from public.pickup_orders where id=pid)<>'100' then raise exception 'Pickup lost exact amount';end if;
 perform public.sales_update_pickup(pid,b,b,p);
 p:=jsonb_set(p,'{0,id}',(select to_jsonb(id) from public.sale_items where sale_id=sid));p:=jsonb_set(p,'{0,manual_line_total}','200');
 perform public.commerce_edit_sale(sid,b,0,p,0,0,'cash','[]',null);
 if (select total from public.sales where id=sid)<>200 or (select line_total from public.sale_items where sale_id=sid)<>200 then raise exception 'Edit lost exact amount';end if;
 failed:=false;begin perform commerce_private.item_total('{"manual_line_total":-1}',1,1);exception when others then failed:=true;end;if not failed then raise exception 'Accepted negative manual amount';end if;
end $test$;
rollback;
