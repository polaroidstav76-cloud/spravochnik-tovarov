begin;
do $test$
declare actor uuid;branch bigint;before_total numeric;lim numeric;amt numeric;s public.sales;x jsonb;
begin
 select user_id into actor from public.staff_accounts where active and role='admin' limit 1;
 select id into branch from public.sales_branches where not coalesce(is_test,false) limit 1;
 if actor is null or branch is null then raise exception 'Missing test context';end if;
 perform set_config('request.jwt.claim.sub',actor::text,true);
 select total_amount,limit_amount into before_total,lim from revenue_private.limits where year=2027;
 amt:=greatest(1,lim-before_total+1);
 s:=jsonb_populate_record(null::public.sales,jsonb_build_object('id',-9026121001,'branch_id',branch,'created_at','2027-01-01T00:00:00+03:00','total',amt,'payment_method','split','status','completed','payment_status','paid'));
 perform revenue_private.sync_sale(s.id,s);
 if (select total_amount from revenue_private.limits where year=2027)<>before_total+amt then raise exception 'Split must count in full';end if;
 if not exists(select 1 from revenue_private.limits where year=2027 and reached_at is not null) then raise exception 'Threshold not latched';end if;
 s.status:='returned';perform revenue_private.sync_sale(s.id,s);
 if (select total_amount from revenue_private.limits where year=2027)<>before_total+amt then raise exception 'Refund reduced counter';end if;
 perform revenue_private.sync_sale(s.id,null);
 if (select total_amount from revenue_private.limits where year=2027)<>before_total then raise exception 'Counter delta incorrect';end if;
 x:=public.sales_annual_revenue_alert();
 if extract(year from now() at time zone 'Europe/Moscow')<2027 and (x->'limits'->0->>'pending')::boolean then raise exception 'Alert activated before 2027';end if;
 if has_function_privilege('anon','public.sales_annual_revenue_alert(text,jsonb)','EXECUTE') then raise exception 'Anonymous access allowed';end if;
 if has_table_privilege('authenticated','revenue_private.limits','SELECT') then raise exception 'Direct table access allowed';end if;
end $test$;
rollback;
