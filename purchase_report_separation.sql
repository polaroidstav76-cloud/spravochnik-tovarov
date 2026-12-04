create table if not exists purchase_private.report_separation_backup(sheet_id bigint primary key,original jsonb,created_at timestamptz default now());
insert into purchase_private.report_separation_backup select id,to_jsonb(s) from public.report_sheets s on conflict do nothing;
create table if not exists purchase_private.expense_separation_backup(branch_id bigint,day date,original jsonb,primary key(branch_id,day));
insert into purchase_private.expense_separation_backup select branch_id,day,to_jsonb(e) from workflow_private.expense_sync e on conflict do nothing;
create or replace function workflow_private.sync_expenses(p_branch bigint,p_day date) returns void language plpgsql security definer set search_path='' as $noauto$ begin return;end $noauto$;
CREATE OR REPLACE FUNCTION purchase_private.report_sync(p_branch bigint, p_day date)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare ctx record;s public.report_sheets;rows jsonb;locks jsonb;header integer;rr record;rd date;cell jsonb;total numeric;missing bigint;known bigint;month_total numeric;month_missing bigint;month_known bigint;guard text;details text;base_comment text;comment_cell jsonb;
begin
 if exists(select 1 from public.sales_branches where id=p_branch and (is_test or is_workshop)) then return;end if;
 begin select * into ctx from public.report_day_row(p_branch,p_day);exception when others then insert into purchase_private.report_errors values(p_branch,p_day,'В общем отчёте нет строки на дату закупки') on conflict(branch_id,day) do update set error=excluded.error;return;end;
 select * into s from public.report_sheets where id=ctx.sheet_id for update;
 rows:=s.data->'rows';locks:=coalesce(s.data->'purchase_readonly_rows','{}');
 select k::int into header from jsonb_each(rows)r(k,v) where k::int between ctx.m_from and ctx.row_no and v->'O'->>'v'='Расходы' and v->'P'->>'v'='Комментарий' order by k::int limit 1;
 if header is null or exists(select 1 from jsonb_each(rows)r(k,v) where k::int between ctx.m_from and ctx.m_to and not locks ? k and (v->'T' ? 'f' or (v->'T'->>'v' is not null and v->'T'->>'v'<>''))) then
 insert into purchase_private.report_errors values(p_branch,p_day,'Столбец T занят или структура отчёта отличается: нужна проверка администратора') on conflict(branch_id,day) do update set error=excluded.error;return;end if;
 for rr in select k,v from jsonb_each(rows)r(k,v) where k::int between ctx.m_from and ctx.m_to loop
  if rr.k::int=header then cell:=coalesce(rr.v->'T','{}')||jsonb_build_object('v','Закупка','purchase_locked',true);
  elsif rr.v->'A'->>'v' ~ '^[0-9]+$' and (rr.v->'A'->>'v')::int between 30000 and 80000 then
   rd:=date '1899-12-30'+(rr.v->'A'->>'v')::int;
   select sum(qty*unit_price),count(*) filter(where unit_price is null),count(unit_price) into total,missing,known from purchase_private.received_lines where branch_id=p_branch and (received_at at time zone 'Europe/Moscow')::date=rd;
   cell:=(coalesce(rr.v->'T','{}')-'v'-'f')||jsonb_build_object('v',case when missing>0 and known=0 then null else coalesce(total,0) end,'purchase_locked',true,'purchase_missing_count',missing);
  elsif rr.k::int=ctx.m_to then
   select sum(qty*unit_price),count(*) filter(where unit_price is null),count(unit_price) into total,missing,known from purchase_private.received_lines where branch_id=p_branch and date_trunc('month',received_at at time zone 'Europe/Moscow')=date_trunc('month',p_day::timestamp);
   cell:=(coalesce(rr.v->'T','{}')-'v'-'f')||jsonb_build_object('v',case when missing>0 and known=0 then null else coalesce(total,0) end,'purchase_locked',true,'purchase_missing_count',missing);
  else continue;end if;
  if rr.k::int<>header then
 select string_agg(name||' — '||qty||' '||unit||case when unit_price is null then ' — цена не указана' else ' × '||unit_price||' ₽ = '||(qty*unit_price)||' ₽' end,E'\n' order by received_at,position) into details
 from purchase_private.received_lines where branch_id=p_branch and case when rr.k::int=ctx.m_to then date_trunc('month',received_at at time zone 'Europe/Moscow')=date_trunc('month',p_day::timestamp) else (received_at at time zone 'Europe/Moscow')::date=rd end;
 comment_cell:=coalesce(rr.v->'P','{}');
 if not comment_cell ? 'f' then
 base_comment:=btrim(regexp_replace(coalesce(comment_cell->>'v',''),'\[Закупки администратора\][\s\S]*?\[/Закупки администратора\]','','g'),E' \t\r\n');
 comment_cell:=comment_cell||jsonb_build_object('v',concat_ws(E'\n',nullif(base_comment,''),case when details is null then null else E'[Закупки администратора]\n'||details||E'\n[/Закупки администратора]' end));
 rr.v:=rr.v||jsonb_build_object('P',comment_cell);
 end if;
 end if;
 rows:=jsonb_set(rows,array[rr.k],rr.v||jsonb_build_object('T',cell));locks:=locks||jsonb_build_object(rr.k,true);
 end loop;
 guard:=current_setting('purchase.receiving_write',true);perform set_config('purchase.receiving_write','1',true);
 update public.report_sheets set data=jsonb_set(jsonb_set(jsonb_set(data,'{rows}',rows),'{purchase_readonly_rows}',locks,true),'{ncols}',to_jsonb(greatest(20,coalesce((data->>'ncols')::int,20)))) ,updated_at=now() where id=s.id;
 perform set_config('purchase.receiving_write',coalesce(guard,''),true);
 delete from purchase_private.report_errors where branch_id=p_branch and day=p_day;
 if public.is_admin() then perform public.report_sync_annual(extract(year from p_day)::int);end if;
end $function$
;
do $restore$
declare r record;d record;cell jsonb;guard text;
begin
 for r in select * from workflow_private.expense_sync where receipt_total<>0 loop
 begin select * into d from public.report_day_row(r.branch_id,r.day);exception when others then continue;end;
 select data->'rows'->d.row_no::text->'O' into cell from public.report_sheets where id=d.sheet_id;
 if not cell ? 'f' and coalesce(nullif(cell->>'v',''),'0')::numeric=r.last_total then
 guard:=current_setting('workflow.expense_syncing',true);perform set_config('workflow.expense_syncing','1',true);
 perform public.report_put_row(d.sheet_id,d.row_no,jsonb_build_object('O',r.manual_amount,'P',r.manual_comment));
 perform public.report_recalc_total(d.sheet_id,d.m_to);perform set_config('workflow.expense_syncing',coalesce(guard,''),true);
 update workflow_private.expense_sync set receipt_total=0,receipt_comment='',last_total=manual_amount,updated_at=now() where branch_id=r.branch_id and day=r.day;
 end if;
 end loop;
end $restore$;
notify pgrst,'reload schema';
do $backfill$
declare a uuid;r record;
begin
 select user_id into a from public.staff_accounts where active and role='admin' limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);
 for r in select distinct branch_id,(received_at at time zone 'Europe/Moscow')::date as d from purchase_private.received_lines loop perform purchase_private.report_sync(r.branch_id,r.d);end loop;
 perform public.report_sync_annual(2026);
end $backfill$;
