begin;
do $test$
declare r record;d record;s public.report_sheets;expected numeric;missing bigint;before_p jsonb;after_p jsonb;a uuid;
begin
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;perform set_config('request.jwt.claim.sub',a::text,true);
 for r in select distinct branch_id,(received_at at time zone 'Europe/Moscow')::date as "day" from purchase_private.received_lines loop
 if exists(select 1 from public.sales_branches where id=r.branch_id and (is_workshop or is_test)) then continue;end if;
 select * into d from public.report_day_row(r.branch_id,r.day);
 select * into s from public.report_sheets where id=d.sheet_id;
 select sum(qty*unit_price),count(*) filter(where unit_price is null) into expected,missing from purchase_private.received_lines where branch_id=r.branch_id and (received_at at time zone 'Europe/Moscow')::date=r.day;
 if coalesce((s.data->'rows'->d.row_no::text->'T'->>'v')::numeric,0)<>coalesce(expected,0) then raise exception 'Wrong purchase total branch %, day %',r.branch_id,r.day;end if;
 if coalesce((s.data->'rows'->d.row_no::text->'T'->>'purchase_missing_count')::int,0)<>missing then raise exception 'Missing prices lost';end if;
 before_p:=s.data->'rows'->d.row_no::text->'P';
 if position('[Закупки администратора]' in coalesce(before_p->>'v',''))=0 then raise exception 'Purchase details missing';end if;
 perform purchase_private.report_sync(r.branch_id,r.day);
 select data->'rows'->d.row_no::text->'P' into after_p from public.report_sheets where id=d.sheet_id;
 if before_p is distinct from after_p then raise exception 'Purchase comment duplicated on repeat';end if;
 end loop;
 for r in select * from workflow_private.expense_sync where receipt_total=0 and original_amount is not null loop
 if r.sheet_id is null then continue;end if;
 -- Only check corrected automatic cells, leaving manual/formula exceptions intact.
 if exists(select 1 from purchase_private.expense_separation_backup b where b.branch_id=r.branch_id and b.day=r.day and (b.original->>'receipt_total')::numeric<>0) then
 select data->'rows'->r.row_no::text->'O' into before_p from public.report_sheets where id=r.sheet_id;
 if (before_p->>'v')::numeric<>r.manual_amount then raise exception 'Manual expenses changed';end if;
 end if;end loop;
end $test$;
rollback;
