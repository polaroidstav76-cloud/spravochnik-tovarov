begin;
do $test$
declare a uuid; result jsonb; actual numeric;expected numeric;
begin
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);
 result:=public.report_sync_annual(2026);
 result:=public.report_sync_annual(2026);if (result->>'updated_sheets')::int<>0 then raise exception 'Sync not idempotent';end if;
 if (select count(*) from public.report_sheets where data->>'archived'='true')<>4 then raise exception 'Archive count mismatch';end if;
 if exists(select 1 from report_finance_private.sheets z join public.report_sheets d on d.id=z.daily_id join public.sales_branches b on b.id=z.branch_id where d.title<>b.name) then raise exception 'Daily rename mismatch';end if;
 if exists(select 1 from report_finance_private.sheets z join public.report_sheets s on s.id=z.annual_id join public.sales_branches b on b.id=z.branch_id where s.title<>b.name||' (отчет за год)' or s.data->'rows'->(s.data->>'finance_header')->'T'->>'v'<>'Закупка') then raise exception 'Annual structure mismatch';end if;
 select sum(amount) into actual from report_finance_private.payroll_month('2026-11-01');
 select sum((value->>'total')::numeric) into expected from jsonb_array_elements(payroll_private.report('2026-11-01','2026-11-30')->'rows');
 if actual is distinct from expected then raise exception 'Payroll allocation differs from amount payable: % vs %',actual,expected;end if;
 if (select data->'rows'->'43'->'E' from public.report_sheets where lower(title)='общий отчет') is distinct from
 (select original->'data'->'rows'->'43'->'E' from report_finance_private.sheet_backup where original->>'title'='Общий отчет') then raise exception 'Historical January salary changed';end if;
 if exists(select 1 from report_finance_private.sheets z join public.report_sheets s on s.id=z.annual_id cross join lateral jsonb_each(s.data->'rows')r where r.key::int between (s.data->>'finance_header')::int+1 and (s.data->>'finance_header')::int+12 and r.value->'Q'->>'f' not like 'ROUND(%*0.035+%*0.02+%*0.02+%*0.035,2)%') then raise exception 'Fee formula mismatch';end if;
end $test$;
rollback;
