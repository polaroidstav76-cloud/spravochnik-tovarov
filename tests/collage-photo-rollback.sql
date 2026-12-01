begin;
do $test$
declare c public.sales_catalog;o jsonb;z record;failed boolean;a uuid;b bigint:=-9026120201;ord bigint;sid bigint;p jsonb;pickup_id bigint;
begin
 select * into c from public.sales_catalog where name='Коллаж (готовые макеты)';
 select value into o from jsonb_array_elements(c.price_options) where lower(value->>'name')='ручной';
 for z in select * from (values(1,150),(5,150),(6,200),(10,200),(11,350),(20,350),(21,500),(30,500),(31,1000),(1000,1000)) v(n,price) loop
 if (commerce_private.price_option(c,jsonb_build_object('price_option_id',o->>'id','photo_count',z.n))->>'price')::numeric<>z.price then raise exception 'Wrong price for %',z.n;end if;
 end loop;
 for z in select * from (values(null::numeric),(0),(-1),(1.5),(1000001)) v(n) loop
 failed:=false;begin perform commerce_private.price_option(c,jsonb_build_object('price_option_id',o->>'id','photo_count',z.n));exception when others then failed:=sqlerrm like '%количество фото%';end;
 if not failed then raise exception 'Invalid photo count accepted: %',z.n;end if;end loop;
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;perform set_config('request.jwt.claim.sub',a::text,true);
 insert into public.sales_branches(id,name) values(b,'__rollback_collage__');insert into public.sales_people(id,name) values(b,'__rollback_collage__');
 insert into public.sales_employees(id,branch_id,person_id,name) values(b,b,b,'__rollback_collage__');insert into public.sales_shifts(id,branch_id,employee_id) values(b,b,b);insert into public.sales_shift_employees(shift_id,employee_id) values(b,b);
 p:=jsonb_build_array(jsonb_build_object('catalog_id',c.id,'quantity',2,'unit_price',200,'price_option_id',o->>'id','photo_count',8));
 ord:=public.sales_create_sale(b,b,'cash',null,p);
 select id into sid from public.sales where branch_id=b and order_number=ord;
 if (select total from public.sales where id=sid)<>400 or not exists(select 1 from public.sale_items where sale_id=sid and price_option->>'photo_count'='8' and item_name like '%8 фото%') then raise exception 'Sale snapshot or total wrong';end if;
 ord:=public.sales_hold_pickup(b,b,p,0,null,null,null,'TEST',null);
 select id into pickup_id from public.pickup_orders where branch_id=b and order_number=ord;
 if (select items->0->>'photo_count' from public.pickup_orders where id=pickup_id)<>'8' then raise exception 'Pickup lost photo count';end if;
 perform public.sales_update_pickup(pickup_id,b,b,p);
 p:=jsonb_set(p,'{0,id}',(select to_jsonb(id) from public.sale_items where sale_id=sid));
 perform public.commerce_edit_sale(sid,b,0,p,0,0,'cash','[]',null);
 if not exists(select 1 from public.sale_items where sale_id=sid and price_option->>'photo_count'='8') then raise exception 'Edit lost photo count';end if;
 p:=commerce_private.calculate('{"kind":"percent","value":10,"retail_only":true}'::jsonb,jsonb_build_array(jsonb_build_object('catalog_id',c.id,'quantity',1,'price_option_id',o->>'id','photo_count',5),jsonb_build_object('catalog_id',c.id,'quantity',1,'price_option_id',o->>'id','photo_count',31)));
 if jsonb_array_length(p->'items')<>2 or (p->>'total')::numeric<>1035 then raise exception 'Promo lost different photo counts: %',p;end if;
end $test$;
rollback;
