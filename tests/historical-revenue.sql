do $test$
declare a uuid; v jsonb; e numeric; b record; raw numeric; baseline jsonb; monthly numeric;
begin
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);
 v:=public.admin_period_summary('2026-01-01 00:00+03','2026-10-01 00:00+03','2025-01-01 00:00+03','2025-10-01 00:00+03',null,'month','Europe/Moscow');
 if (v->'cur'->>'revenue')::numeric<>(select coalesce(sum(revenue),0) from public.historical_monthly_revenue) then raise exception 'Jan-Sep revenue mismatch: %',v->'cur';end if;
 select sum((value->>'rev')::numeric) into monthly from jsonb_array_elements(v->'series');
 if monthly<>(select coalesce(sum(revenue),0) from public.historical_monthly_revenue) then raise exception 'Monthly chart mismatch: %',monthly;end if;
 for b in select branch_id,sum(revenue) total from public.historical_monthly_revenue group by branch_id loop
  v:=public.admin_period_summary('2026-01-01 00:00+03','2026-10-01 00:00+03','2025-01-01 00:00+03','2025-10-01 00:00+03',b.branch_id,'month','Europe/Moscow');
  if (v->'cur'->>'revenue')::numeric<>b.total then raise exception 'Branch mismatch';end if;
 end loop;
 for b in select branch_id,revenue_month,revenue from public.historical_monthly_revenue loop
  v:=public.admin_period_summary(b.revenue_month::timestamp at time zone 'Europe/Moscow',(b.revenue_month+interval '1 month') at time zone 'Europe/Moscow','2025-01-01 00:00+03','2025-02-01 00:00+03',b.branch_id,'day','Europe/Moscow');
  if (v->'cur'->>'revenue')::numeric<>b.revenue then raise exception 'Monthly branch mismatch';end if;
 end loop;
 v:=public.admin_period_summary('2026-10-01 00:00+03','2026-12-01 00:00+03','2025-10-01 00:00+03','2025-12-01 00:00+03',null,'day','Europe/Moscow');
 baseline:=public.admin_period_summary_sales_only('2026-10-01 00:00+03','2026-12-01 00:00+03','2025-10-01 00:00+03','2025-12-01 00:00+03',null,'day','Europe/Moscow');
 if v->'cur'->>'revenue' is distinct from baseline->'cur'->>'revenue' or v->'cur'->>'count' is distinct from baseline->'cur'->>'count' then raise exception 'Live months changed';end if;
 v:=public.admin_period_summary('2026-01-02 00:00+03','2026-01-05 00:00+03','2025-01-01 00:00+03','2025-02-01 00:00+03',null,'day','Europe/Moscow');
 if (v->'cur'->>'historicalRevenue')::numeric<>0 or (v->>'historicalPartialMonths')::integer=0 then raise exception 'Partial monthly data was invented';end if;
 v:=public.admin_period_summary('2026-01-01 00:00+03','2027-01-01 00:00+03','2025-01-01 00:00+03','2026-01-01 00:00+03',null,'month','Europe/Moscow');
 baseline:=public.admin_period_summary_sales_only('2026-01-01 00:00+03','2027-01-01 00:00+03','2025-01-01 00:00+03','2026-01-01 00:00+03',null,'month','Europe/Moscow');
 select coalesce(sum(s.total),0) into raw from public.sales s where s.created_at>='2026-09-01 00:00+03' and s.created_at<'2026-10-01 00:00+03' and s.status='completed' and s.payment_status<>'unpaid' and s.branch_id in(select branch_id from public.historical_monthly_revenue);
 if (v->'cur'->>'revenue')::numeric<>(baseline->'cur'->>'revenue')::numeric+(select coalesce(sum(revenue),0) from public.historical_monthly_revenue)-raw then raise exception 'Yearly revenue double counted';end if;
 if v->'cur'->>'count' is distinct from baseline->'cur'->>'count' then raise exception 'Fabricated receipts';end if;
end $test$;
