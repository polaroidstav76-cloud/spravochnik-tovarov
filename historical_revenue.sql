create table public.historical_monthly_revenue (
 branch_id bigint not null references public.sales_branches(id),
 revenue_month date not null check (extract(day from revenue_month)=1),
 revenue numeric(14,2) not null check(revenue>=0),
 source text not null default 'previous_program',
 created_at timestamptz not null default now(),
 primary key(branch_id,revenue_month)
);
alter table public.historical_monthly_revenue enable row level security;
create policy historical_revenue_admin on public.historical_monthly_revenue for all to authenticated using(public.is_admin()) with check(public.is_admin());
revoke all on public.historical_monthly_revenue from anon;
grant select,insert,update,delete on public.historical_monthly_revenue to authenticated;
-- Месячные суммы импортируются отдельно в Supabase, без публикации финансовых данных в GitHub.
CREATE OR REPLACE FUNCTION public.admin_period_summary_sales_only(p_from timestamp with time zone, p_to timestamp with time zone, p_prev_from timestamp with time zone, p_prev_to timestamp with time zone, p_branch_id bigint DEFAULT NULL::bigint, p_bucket text DEFAULT 'day'::text, p_tz text DEFAULT 'Europe/Moscow'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v jsonb; v_step interval;
begin
  if not public.is_admin() then raise exception 'Сводка доступна только администратору'; end if;
  if p_bucket not in ('hour','day','week','month') then raise exception 'Некорректная группировка'; end if;
  v_step:=('1 '||p_bucket)::interval;
  with s as (
    select x.*, case when x.created_at>=p_from and x.created_at<p_to then 'cur' else 'prev' end as per
    from public.sales x
    where ((x.created_at>=p_from and x.created_at<p_to) or (x.created_at>=p_prev_from and x.created_at<p_prev_to)) and x.status='completed' and x.payment_status<>'unpaid'
      and (p_branch_id is null or x.branch_id=p_branch_id) and not public.is_test_branch(x.branch_id)
  ), it as (
    select i.*, s.per, coalesce(nullif(c.category,''),'Без категории') as cat
    from public.sale_items i join s on s.id=i.sale_id left join public.sales_catalog c on c.id=i.catalog_id
  ), tot as (
    select per, sum(total) rev, count(*) cnt, sum(discount_amount) disc, sum(loyalty_points_used) pts,
      count(*) filter (where loyalty_customer_id is not null) club
    from s group by per
  ), costs as (select per, sum(coalesce(cost_total,0)) cost, count(*) filter (where cost_price is null) no_cost from it group by per),
  rets as (
    select case when r.created_at>=p_from and r.created_at<p_to then 'cur' else 'prev' end per, sum(r.amount) amt, count(*) cnt
    from public.sales_returns r where ((r.created_at>=p_from and r.created_at<p_to) or (r.created_at>=p_prev_from and r.created_at<p_prev_to)) and (p_branch_id is null or r.branch_id=p_branch_id) and not public.is_test_branch(r.branch_id) group by 1
  ), newc as (
    select case when c.created_at>=p_from and c.created_at<p_to then 'cur' else 'prev' end per, count(*) cnt
    from public.loyalty_customers c where (c.created_at>=p_from and c.created_at<p_to) or (c.created_at>=p_prev_from and c.created_at<p_prev_to) group by 1
  ), sh as (
    select case when x.started_at>=p_from and x.started_at<p_to then 'cur' else 'prev' end per, count(*) cnt
    from public.sales_shifts x where ((x.started_at>=p_from and x.started_at<p_to) or (x.started_at>=p_prev_from and x.started_at<p_prev_to)) and (p_branch_id is null or x.branch_id=p_branch_id) and not public.is_test_branch(x.branch_id) group by 1
  ), per_obj as (
    select p.per, jsonb_build_object('revenue',coalesce(t.rev,0),'count',coalesce(t.cnt,0),'discount',coalesce(t.disc,0),'points',coalesce(t.pts,0),
      'club',coalesce(t.club,0),'cost',coalesce(c.cost,0),'noCostItems',coalesce(c.no_cost,0),'returns',coalesce(r.amt,0),'returnsCount',coalesce(r.cnt,0),
      'newCustomers',coalesce(n.cnt,0),'shifts',coalesce(h.cnt,0)) o
    from (values('cur'),('prev')) p(per)
    left join tot t on t.per=p.per left join costs c on c.per=p.per left join rets r on r.per=p.per
    left join newc n on n.per=p.per left join sh h on h.per=p.per
  ), items as (
    select item_name name, max(cat) cat,
      sum(quantity) filter (where per='cur') qty, sum(line_total) filter (where per='cur') rev, sum(cost_total) filter (where per='cur') cost,
      sum(quantity) filter (where per='prev') pqty, sum(line_total) filter (where per='prev') prev
    from it group by item_name
  ), cats as (
    select cat name, sum(line_total) filter (where per='cur') rev, sum(line_total) filter (where per='prev') prev from it group by cat
  ), br as (
    select coalesce(b.name,'?') name, sum(s.total) filter (where per='cur') rev, count(*) filter (where per='cur') cnt,
      sum(s.total) filter (where per='prev') prev, count(*) filter (where per='prev') pcnt
    from s left join public.sales_branches b on b.id=s.branch_id group by 1
  ), em as (
    select coalesce(pp.name,e.name,'?') name, sum(s.total) filter (where per='cur') rev, count(*) filter (where per='cur') cnt,
      sum(s.total) filter (where per='prev') prev, count(*) filter (where per='prev') pcnt
    from s left join public.sales_employees e on e.id=s.employee_id left join public.sales_people pp on pp.id=e.person_id group by 1
  ), pay as (
    select p.payment_method m, sum(p.amount) filter (where s.per='cur') amt, sum(p.amount) filter (where s.per='prev') prev
    from public.sale_payments p join s on s.id=p.sale_id group by 1
  ), cur_b as (
    select g b from generate_series(date_trunc(p_bucket,p_from at time zone p_tz), (p_to at time zone p_tz)-interval '1 second', v_step) g
  ), prev_b as (
    select g b from generate_series(date_trunc(p_bucket,p_prev_from at time zone p_tz), (p_prev_to at time zone p_tz)-interval '1 second', v_step) g
  ), sb as (
    select per, date_trunc(p_bucket, created_at at time zone p_tz) b, sum(total) rev, count(*) cnt from s group by 1,2
  ), wd as (
    select extract(isodow from created_at at time zone p_tz)::int d, sum(total) rev, count(*) cnt from s where per='cur' group by 1
  ), hr as (
    select extract(hour from created_at at time zone p_tz)::int h, sum(total) rev, count(*) cnt from s where per='cur' group by 1
  ), cash as (
    select x.started_at, b.name branch, x.open_cash, x.open_cash_expected
    from public.sales_shifts x left join public.sales_branches b on b.id=x.branch_id
    where x.started_at>=p_from and x.started_at<p_to and (p_branch_id is null or x.branch_id=p_branch_id) and not public.is_test_branch(x.branch_id)
      and x.open_cash is not null and x.open_cash_expected is not null and x.open_cash<>x.open_cash_expected
  ), tests as (
    select r.product_id, p.name, count(*) cnt, round(avg(r.score*100.0/r.total)) pct
    from public.guide_test_results r left join public.products p on p.id=r.product_id
    where r.created_at>=p_from and r.created_at<p_to group by 1,2
  )
  select jsonb_build_object(
    'cur',(select o from per_obj where per='cur'),
    'prev',(select o from per_obj where per='prev'),
    'items',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'cat',cat,'qty',coalesce(qty,0),'rev',coalesce(rev,0),'cost',coalesce(cost,0),'pqty',coalesce(pqty,0),'prev',coalesce(prev,0)) order by coalesce(rev,0) desc),'[]') from items),
    'cats',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'rev',coalesce(rev,0),'prev',coalesce(prev,0)) order by coalesce(rev,0) desc),'[]') from cats),
    'branches',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'rev',coalesce(rev,0),'cnt',cnt,'prev',coalesce(prev,0),'pcnt',pcnt) order by coalesce(rev,0) desc),'[]') from br),
    'employees',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'rev',coalesce(rev,0),'cnt',cnt,'prev',coalesce(prev,0),'pcnt',pcnt) order by coalesce(rev,0) desc),'[]') from em),
    'payments',(select coalesce(jsonb_agg(jsonb_build_object('method',m,'amt',coalesce(amt,0),'prev',coalesce(prev,0)) order by coalesce(amt,0) desc),'[]') from pay),
    'series',(select coalesce(jsonb_agg(jsonb_build_object('b',to_char(cb.b,'YYYY-MM-DD"T"HH24:MI'),'rev',coalesce(x.rev,0),'cnt',coalesce(x.cnt,0)) order by cb.b),'[]') from cur_b cb left join sb x on x.per='cur' and x.b=cb.b),
    'prevSeries',(select coalesce(jsonb_agg(jsonb_build_object('b',to_char(pb.b,'YYYY-MM-DD"T"HH24:MI'),'rev',coalesce(x.rev,0),'cnt',coalesce(x.cnt,0)) order by pb.b),'[]') from prev_b pb left join sb x on x.per='prev' and x.b=pb.b),
    'weekdays',(select coalesce(jsonb_agg(jsonb_build_object('d',d,'rev',rev,'cnt',cnt) order by d),'[]') from wd),
    'hours',(select coalesce(jsonb_agg(jsonb_build_object('h',h,'rev',rev,'cnt',cnt) order by h),'[]') from hr),
    'cashIssues',(select coalesce(jsonb_agg(jsonb_build_object('at',started_at,'branch',branch,'actual',open_cash,'expected',open_cash_expected) order by started_at),'[]') from cash),
    'tests',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'cnt',cnt,'pct',pct) order by pct),'[]') from tests),
    'pickups',(select jsonb_build_object('count',count(*),'sum',coalesce(sum(total),0),
        'overdue',count(*) filter (where created_at<now()-interval '2 days'),'overdueSum',coalesce(sum(total) filter (where created_at<now()-interval '2 days'),0))
      from public.pickup_orders where status='pending' and (p_branch_id is null or branch_id=p_branch_id) and not public.is_test_branch(branch_id)),
    'debts',(select coalesce(sum(d.amount),0) from public.customer_debts d join public.sales x on x.id=d.sale_id where d.paid_at is null and x.status='completed' and not public.is_test_branch(x.branch_id))
  ) into v;
  return v;
end $function$
;
revoke all on function public.admin_period_summary_sales_only(timestamptz,timestamptz,timestamptz,timestamptz,bigint,text,text) from public,anon,authenticated;
create or replace function public.admin_period_summary(p_from timestamptz,p_to timestamptz,p_prev_from timestamptz,p_prev_to timestamptz,p_branch_id bigint default null,p_bucket text default 'day',p_tz text default 'Europe/Moscow')
returns jsonb language plpgsql stable security definer set search_path='' as $history$
declare v jsonb; r record; per text; start_at timestamptz; end_at timestamptz; covered numeric; delta numeric; hist numeric;
 live numeric; rows jsonb:='[]'; branch_rows jsonb; bo jsonb; series_rows jsonb; included boolean; partial_count integer:=0;
begin
 if not public.is_admin() then raise exception 'Сводка доступна только администратору'; end if;
 v:=public.admin_period_summary_sales_only(p_from,p_to,p_prev_from,p_prev_to,p_branch_id,p_bucket,p_tz);
 foreach per in array array['cur','prev'] loop
   start_at:=case when per='cur' then p_from else p_prev_from end;
   end_at:=case when per='cur' then p_to else p_prev_to end;
   live:=(v->per->>'revenue')::numeric;hist:=0;
   v:=jsonb_set(v,array[per,'liveRevenue'],to_jsonb(live));
   for r in select h.*,b.name,(h.revenue_month::timestamp at time zone 'Europe/Moscow') month_start,
     ((h.revenue_month+interval '1 month') at time zone 'Europe/Moscow') month_end
     from public.historical_monthly_revenue h join public.sales_branches b on b.id=h.branch_id
     where (p_branch_id is null or h.branch_id=p_branch_id) and not b.is_test
       and (h.revenue_month::timestamp at time zone 'Europe/Moscow')<end_at
       and ((h.revenue_month+interval '1 month') at time zone 'Europe/Moscow')>start_at
     order by h.revenue_month,b.name loop
     included:=start_at<=r.month_start and end_at>=r.month_end;
     if not included then partial_count:=partial_count+1;continue;end if;
     select coalesce(sum(s.total),0) into covered from public.sales s
       where s.branch_id=r.branch_id and s.created_at>=r.month_start and s.created_at<r.month_end
         and s.status='completed' and s.payment_status<>'unpaid';
     delta:=r.revenue-covered;hist:=hist+r.revenue;
     v:=jsonb_set(v,array[per,'revenue'],to_jsonb((v->per->>'revenue')::numeric+delta));
     rows:=rows||jsonb_build_array(jsonb_build_object('period',per,'month',r.revenue_month,'branch',r.name,'revenue',r.revenue,'coveredSalesRevenue',covered));
     select value into bo from jsonb_array_elements(v->'branches') where value->>'name'=r.name limit 1;
     bo:=coalesce(bo,jsonb_build_object('name',r.name,'rev',0,'prev',0,'cnt',0,'pcnt',0,'liveRev',0));
     if not bo ? 'liveRev' then bo:=bo||jsonb_build_object('liveRev',bo->'rev');end if;
     if per='cur' then bo:=jsonb_set(bo,'{rev}',to_jsonb((bo->>'rev')::numeric+delta));
     else bo:=jsonb_set(bo,'{prev}',to_jsonb((bo->>'prev')::numeric+delta));end if;
     select coalesce(jsonb_agg(value),'[]') into branch_rows from jsonb_array_elements(v->'branches') where value->>'name'<>r.name;
     v:=jsonb_set(v,'{branches}',branch_rows||jsonb_build_array(bo));
     if p_bucket='month' then
       select coalesce(jsonb_agg(case when substring(value->>'b',1,7)=to_char(r.revenue_month,'YYYY-MM')
         then jsonb_set(value,'{rev}',to_jsonb((value->>'rev')::numeric+delta)) else value end order by ordinality),'[]')
       into series_rows from jsonb_array_elements(v->case when per='cur' then 'series' else 'prevSeries' end) with ordinality;
       v:=jsonb_set(v,array[case when per='cur' then 'series' else 'prevSeries' end],series_rows);
     end if;
   end loop;
   v:=jsonb_set(v,array[per,'historicalRevenue'],to_jsonb(hist));
 end loop;
 select coalesce(jsonb_agg(value order by (value->>'rev')::numeric desc),'[]') into branch_rows from jsonb_array_elements(v->'branches');
 return jsonb_set(v,'{branches}',branch_rows)||jsonb_build_object('historicalMonths',rows,'historicalPartialMonths',partial_count);
end $history$;
notify pgrst,'reload schema';

