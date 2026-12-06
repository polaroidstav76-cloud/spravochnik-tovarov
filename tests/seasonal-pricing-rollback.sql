begin;
do $test$
declare a uuid;b bigint:=-9026120601;c bigint:=-9026120601;ord bigint;sid bigint;p jsonb;q jsonb;
begin
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;
 if a is null then raise exception 'No administrator for test';end if;
 perform set_config('request.jwt.claim.sub',a::text,true);
 perform public.sales_set_seasonal_pricing(true);
 if not (public.sales_seasonal_pricing()->>'enabled')::boolean then raise exception 'Toggle failed';end if;
 insert into public.sales_branches(id,name) values(b,'__rollback_seasonal__');
 insert into public.sales_people(id,name) values(b,'__rollback_seasonal__');
 insert into public.sales_employees(id,branch_id,person_id,name) values(b,b,b,'__rollback_seasonal__');
 insert into public.sales_shifts(id,branch_id,employee_id) values(b,b,b);
 insert into public.sales_shift_employees(shift_id,employee_id) values(b,b);
 insert into public.sales_catalog(id,name,item_type,price,wholesale_prices) values(c,'Seasonal TEST','service',101,'[{"min_qty":10,"price":80}]');
 q:=commerce_private.calculate('{"kind":"percent","value":10,"retail_only":false}',jsonb_build_array(jsonb_build_object('catalog_id',c,'quantity',10,'_seasonal',jsonb_build_object('percent',30))));
 if (q->>'normal_total')::numeric<>1040 or (q->>'total')::numeric<>936 then raise exception 'Wholesale/promo mismatch: %',q;end if;
 p:=jsonb_build_array(jsonb_build_object('catalog_id',c,'quantity',10,'unit_price',104,'_seasonal',jsonb_build_object('percent',30,'priced',true)));
 ord:=public.sales_create_sale(b,b,'cash',null,p);
 select id into sid from public.sales where branch_id=b and order_number=ord;
 if (select total from public.sales where id=sid)<>1040 then raise exception 'Wrong persisted total';end if;
 perform public.sales_set_seasonal_pricing(false);
 if (select total from public.sales where id=sid)<>1040 then raise exception 'Disable repriced existing sale';end if;
 if (select price from public.sales_catalog where id=c)<>101 then raise exception 'Catalog changed';end if;
 p:=jsonb_build_array(jsonb_build_object('catalog_id',c,'quantity',3,'unit_price',303.33,'manual_line_total',910));
 ord:=public.sales_create_sale(b,b,'cash',null,p);
 if (select total from public.sales where branch_id=b and order_number=ord)<>910 then raise exception 'Manual line mismatch';end if;
end $test$;
rollback;
