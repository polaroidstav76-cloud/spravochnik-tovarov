begin;
do $test$
declare v_phone text; customer uuid; actual numeric; count_found integer; actor uuid;
begin
 loop
  v_phone:='7900'||lpad((floor(random()*10000000)::integer)::text,7,'0');
  exit when not exists(select 1 from public.loyalty_customers where public.loyalty_normalize_phone(loyalty_customers.phone)=v_phone);
 end loop;
 insert into public.loyalty_customers(name,phone) values('__service_access_test',v_phone) returning id into customer;
 insert into public.loyalty_transactions(customer_id,transaction_type,order_amount,points,available_at) values(customer,'adjustment',0,123.45,now()-interval '1 hour');
 perform set_config('request.jwt.claim.sub','',true);
 perform set_config('request.jwt.claims','{"role":"service_role"}',true);
 select count(*) into count_found from public.loyalty_find_customers(v_phone) where customer_id=customer;
 if count_found<>1 then raise exception 'Service role did not find the positive card';end if;
 select balance into actual from public.loyalty_find_customers(v_phone) where customer_id=customer;
 if actual<>123.45 then raise exception 'Wrong balance: %',actual;end if;
 perform set_config('request.jwt.claims','{"role":"anon"}',true);
 select count(*) into count_found from public.loyalty_find_customers(v_phone) where customer_id=customer;
 if count_found<>0 then raise exception 'Anonymous lookup exposed a card';end if;
 perform set_config('request.jwt.claims','{"role":"authenticated"}',true);
 select count(*) into count_found from public.loyalty_find_customers(v_phone) where customer_id=customer;
 if count_found<>0 then raise exception 'Non-staff lookup exposed a card';end if;
 select user_id into actor from public.staff_accounts where active limit 1;
 if actor is null then raise exception 'No staff fixture';end if;
 perform set_config('request.jwt.claim.sub',actor::text,true);
 select count(*) into count_found from public.loyalty_find_customers(v_phone) where customer_id=customer;
 if count_found<>1 then raise exception 'Staff access regressed';end if;
end $test$;
rollback;
select 'PASS: service key returns exact positive balance, staff access preserved, anon and non-staff denied; fixture rolled back' result;
