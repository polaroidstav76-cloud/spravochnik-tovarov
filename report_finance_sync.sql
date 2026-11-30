create schema if not exists report_finance_private;
revoke all on schema report_finance_private from public,anon,authenticated;
create table report_finance_private.sheet_backup(sheet_id bigint primary key,original jsonb not null,created_at timestamptz not null default now());
insert into report_finance_private.sheet_backup select id,to_jsonb(s),now() from public.report_sheets s;
create table report_finance_private.sheets(branch_id bigint primary key,daily_id bigint not null,annual_id bigint not null);
insert into report_finance_private.sheets
select b.id,d.id,a.id from (values
 ('Тухачевского 26/4','Перс Выручка','Перспективный'),('45 параллель 75','Олимп Выручка','Олимпийский'),
 ('Тухачевского 26/10','Мак Выручка','Мак'),('Доваторцев 84/6','Белый город выручка','Белый Город')) x(address,daily_title,annual_title)
join public.sales_branches b on b.name=x.address join public.report_sheets d on lower(d.title)=lower(x.daily_title) join public.report_sheets a on lower(a.title)=lower(x.annual_title);
do $rename$
declare s record;m record;r record;c record;d jsonb;v jsonb;f text;new_title text;
begin
 if (select count(*) from report_finance_private.sheets)<>4 then raise exception 'Не найдены четыре пары листов';end if;
 -- Rename references before sheet titles. Backups preserve every original row and formula.
 for s in select * from public.report_sheets order by id for update loop
  d:=s.data;
  for r in select * from jsonb_each(d->'rows') loop
   v:=r.value;
   for c in select * from jsonb_each(v) loop
    if c.value ? 'f' then
     f:=c.value->>'f';
     for m in select old_title,new_name from (
      select a.title old_title,b.name||' (отчет за год)' new_name from report_finance_private.sheets z join public.report_sheets a on a.id=z.annual_id join public.sales_branches b on b.id=z.branch_id
      union all select a.title,b.name from report_finance_private.sheets z join public.report_sheets a on a.id=z.daily_id join public.sales_branches b on b.id=z.branch_id
     )q order by length(old_title) desc loop
      f:=regexp_replace(f,quote_literal(m.old_title)||'!',quote_literal(m.new_name)||'!','gi');
      f:=regexp_replace(f,m.old_title||'!',quote_literal(m.new_name)||'!','gi');
     end loop;
     if f is distinct from c.value->>'f' then v:=jsonb_set(v,array[c.key],c.value||jsonb_build_object('f',f));end if;
    end if;
   end loop;
   if v is distinct from r.value then d:=jsonb_set(d,array['rows',r.key],v);end if;
  end loop;
  update public.report_sheets set data=d,updated_at=now() where id=s.id;
 end loop;
 for m in select z.*,b.name from report_finance_private.sheets z join public.sales_branches b on b.id=z.branch_id loop
  update public.report_sheets set title=m.name,data=data||jsonb_build_object('report_kind','daily'),updated_at=now() where id=m.daily_id;
  update public.report_sheets set title=m.name||' (отчет за год)',data=data||jsonb_build_object('report_kind','annual','finance_branch_id',m.branch_id),updated_at=now() where id=m.annual_id;
 end loop;
 update public.report_sheets set data=data||jsonb_build_object('archived',true,'report_kind',case when jsonb_array_length(months)>0 then 'daily' else 'annual' end),staff_visible=false,updated_at=now()
 where lower(title) in('мира','ленина','мира выручка','ленина выручка');
end $rename$;

create or replace function report_finance_private.payroll_month(p_month date) returns table(branch_id bigint,amount numeric)
language plpgsql security definer set search_path='' as $pay$
#variable_conflict use_column
declare pay jsonb;
begin
 if not public.is_admin() then raise exception 'Только администратор';end if;
 pay:=payroll_private.report(p_month,(p_month+interval '1 month'-interval '1 day')::date);
 return query
 with members as (
 select distinct on(s.id,coalesce('p:'||e.person_id,'e:'||e.id)) s.id shift_id,s.branch_id,(s.started_at at time zone 'Europe/Moscow')::date work_day,s.started_at,s.no_pay,e.person_id,
 coalesce('p:'||e.person_id,'e:'||e.id) person_key,coalesce(r.shift_rate,0) shift_rate,coalesce(r.retouch_rate,100) retouch_rate,
 (se.is_lead or (select count(*) from public.sales_shift_employees where shift_id=s.id)=1) retouch_lead
 from public.sales_shifts s join public.sales_branches b on b.id=s.branch_id join public.sales_shift_employees se on se.shift_id=s.id join public.sales_employees e on e.id=se.employee_id
 left join lateral(select pr.shift_rate,pr.retouch_rate from public.sales_pay_rates pr where pr.employee_id=e.id and pr.branch_id=s.branch_id and pr.is_active order by pr.id desc limit 1)r on true
 where s.started_at>=(p_month::timestamp at time zone 'Europe/Moscow') and s.started_at<((p_month+interval '1 month') at time zone 'Europe/Moscow') and not b.is_test
 order by s.id,coalesce('p:'||e.person_id,'e:'||e.id),coalesce(r.shift_rate,0) desc,se.is_lead desc
 ),days as(select distinct on(person_key,work_day) * from members where not coalesce(no_pay,false) order by person_key,work_day,shift_rate desc,started_at,shift_id),
 gross as(
 select person_key,person_id,d.branch_id,sum(shift_rate) value from days d group by 1,2,3
 union all
 select m.person_key,m.person_id,m.branch_id,sum(i.quantity*m.retouch_rate) from members m join public.sales s on s.shift_id=m.shift_id and s.status='completed' and s.payment_status<>'unpaid'
 join public.sale_items i on i.sale_id=s.id and i.item_type='service' and i.item_name ~* 'ретуш' where m.retouch_lead group by 1,2,3
 ),weights as(select person_key,person_id,g.branch_id,sum(value) value from gross g group by 1,2,3),
 persons as(select x->>'person_id' person_id,(x->>'total')::numeric total,x->>'name' name from jsonb_array_elements(pay->'rows')x),
 allocation as(
 select p.person_id,p.total,w.branch_id,w.value/sum(w.value) over(partition by p.person_id) share from persons p join weights w on w.person_id::text=p.person_id where w.value>0
 union all
 select p.person_id,p.total,coalesce((select s.branch_id from public.sales_shifts s join public.sales_shift_employees se on se.shift_id=s.id join public.sales_employees e on e.id=se.employee_id join public.sales_branches b on b.id=s.branch_id where e.person_id::text=p.person_id and not b.is_test and s.started_at<((p_month+interval '1 month') at time zone 'Europe/Moscow') order by s.started_at desc,s.id desc limit 1),0::bigint),1::numeric
 from persons p where not exists(select 1 from weights w where w.person_id::text=p.person_id and w.value>0)
 ), rounded as(select *,round(total*share,2) value,row_number() over(partition by person_id order by branch_id) rn from allocation),
 fixed as(select r.branch_id,value+case when rn=1 then total-sum(value) over(partition by person_id) else 0 end value from rounded r)
 select f.branch_id,sum(value) from fixed f group by f.branch_id;
end $pay$;
revoke all on function report_finance_private.payroll_month(date) from public,anon,authenticated;

create or replace function public.report_sync_annual(p_year integer default 2026) returns jsonb
language plpgsql security definer set search_path='' as $sync$
#variable_conflict use_column
declare z record;s public.report_sheets;d jsonb;rows jsonb;header int;first_row int;last_row int;total_row int;r int;mm int;c text;cell jsonb;purchase numeric;missing bigint;salary numeric;pay jsonb:='{}';part jsonb;yr date;cutover date;workshop numeric;fee text;formula text;bank_delta numeric;changes int:=0;general_id bigint;g public.report_sheets;gr jsonb;gh int;gf int;gt int;
begin
 if not public.is_admin() then raise exception 'Только администратор';end if;
 if p_year<2026 or p_year>2100 then raise exception 'Некорректный год';end if;
 if not pg_try_advisory_xact_lock(hashtextextended('annual-report-sync',0)) then return jsonb_build_object('busy',true);end if;
 select date_trunc('month',min(started_at at time zone 'Europe/Moscow'))::date into cutover from public.sales_shifts s join public.sales_branches b on b.id=s.branch_id where not b.is_test;
 for mm in 1..12 loop
  yr:=make_date(p_year,mm,1);
  if yr>=cutover and yr<=(now() at time zone 'Europe/Moscow')::date then
   select coalesce(jsonb_object_agg(branch_id::text,amount),'{}') into part from report_finance_private.payroll_month(yr);
   pay:=pay||jsonb_build_object(mm::text,part);
  end if;
 end loop;
 for z in select z.*,b.name from report_finance_private.sheets z join public.sales_branches b on b.id=z.branch_id loop
  select * into s from public.report_sheets where id=z.annual_id for update;d:=s.data;rows:=d->'rows';
  select max(k::int)+1 into header from jsonb_each(rows) x(k,v) where v->'A'->>'v' like '%'||p_year::text||'%' and coalesce(v->'B'->>'v','')='';
  if header is null then continue;end if;
  first_row:=header+1;last_row:=header+12;total_row:=header+13;
  rows:=jsonb_set(rows,array[(header-1)::text,'A'],coalesce(rows->(header-1)::text->'A','{}')||jsonb_build_object('v',z.name||', '||p_year::text||' ГОД'));
  rows:=jsonb_set(rows,array[header::text,'T'],jsonb_build_object('v','Закупка','finance_locked',true),true);
  for mm in 1..12 loop
   yr:=make_date(p_year,mm,1);r:=header+mm;
   if pay ? mm::text then
    salary:=coalesce((pay->mm::text->>z.branch_id::text)::numeric,0);
    rows:=jsonb_set(rows,array[r::text,'E'],(coalesce(rows->r::text->'E','{}')-'f')||jsonb_build_object('v',salary,'finance_locked',true));
   end if;
   select coalesce(sum(qty*unit_price),0),count(*) filter(where unit_price is null) into purchase,missing from purchase_private.received_lines
   where branch_id=z.branch_id and received_at>=(yr::timestamp at time zone 'Europe/Moscow') and received_at<((yr+interval '1 month') at time zone 'Europe/Moscow');
   rows:=jsonb_set(rows,array[r::text,'T'],jsonb_build_object('v',purchase,'finance_locked',true,'finance_missing_count',missing));
   with payments as (
    select p.sale_id,p.payment_method,sum(p.amount) amount from public.sale_payments p join public.sales sale on sale.id=p.sale_id
    where sale.branch_id=z.branch_id and sale.status='completed' and sale.payment_status<>'unpaid'
    and sale.created_at>=(yr::timestamp at time zone 'Europe/Moscow') and sale.created_at<((yr+interval '1 month') at time zone 'Europe/Moscow')
    and p.payment_method in('card','qr','link','bank_account') group by p.sale_id,p.payment_method
   ), fees as(select amount*case when payment_method in('card','bank_account') then 0.035 else 0.02 end amount from payments)
   select coalesce(sum(round(amount,2)),0)-round(coalesce(sum(amount),0),2) into bank_delta from fees;
   formula:='ROUND(J'||r||'*0.035+K'||r||'*0.02+L'||r||'*0.02+M'||r||'*0.035,2)'||case when bank_delta=0 then '' else '+('||bank_delta::text||')' end;
   rows:=jsonb_set(rows,array[r::text,'Q'],(coalesce(rows->r::text->'Q','{}')-'v')||jsonb_build_object('f',formula,'finance_locked',true));
   formula:='B'||r||'-SUM(C'||r||':E'||r||')-SUM(N'||r||':R'||r||')-T'||r;
   rows:=jsonb_set(rows,array[r::text,'S'],(coalesce(rows->r::text->'S','{}')-'v')||jsonb_build_object('f',formula,'finance_locked',true));
  end loop;
  for mm in 2..20 loop c:=public.report_col_name(mm);
   rows:=jsonb_set(rows,array[total_row::text,c],coalesce(rows->total_row::text->c,'{}')||jsonb_build_object('f','SUM('||c||first_row||':'||c||last_row||')','finance_locked',true));
  end loop;
  d:=jsonb_set(d,'{rows}',rows)||jsonb_build_object('finance_year',p_year,'finance_header',header,'finance_note','Зарплата — к выплате. При работе на нескольких филиалах распределяется пропорционально начислениям за смены и ретушь. Закупки без указанной цены в сумму не входят.');
  if d is distinct from s.data then update public.report_sheets set data=d,updated_at=now() where id=s.id;changes:=changes+1;end if;
 end loop;
 select * into g from public.report_sheets where lower(title)='общий отчет' for update;
 gr:=g.data->'rows';select max(k::int)+1 into gh from jsonb_each(gr)x(k,v) where v->'A'->>'v' like '%'||p_year::text||'%' and coalesce(v->'B'->>'v','')='';
 if gh is not null then
  gf:=gh+1;gt:=gh+13;
  gr:=jsonb_set(gr,array[gh::text,'AF'],jsonb_build_object('v','Закупка','finance_locked',true));
  gr:=jsonb_set(gr,array[gh::text,'AD'],coalesce(gr->gh::text->'AD','{}')||jsonb_build_object('v','Мастерская','finance_locked',true));
  for mm in 1..12 loop
   r:=gh+mm;yr:=make_date(p_year,mm,1);
   -- Existing payroll from the old programme is retained before the first live payroll month.
   if pay ? mm::text then
    select coalesce(sum((value)::numeric),0) into salary from jsonb_each_text(pay->mm::text) where key='0' or key::bigint in(select branch_id from report_finance_private.sheets);
    gr:=jsonb_set(gr,array[r::text,'E'],(coalesce(gr->r::text->'E','{}')-'f')||jsonb_build_object('v',salary,'finance_locked',true));
   end if;
   formula:='0';fee:='0';
   for z in select s.title,(s.data->>'finance_header')::int h from report_finance_private.sheets z join public.report_sheets s on s.id=z.annual_id where s.data->>'finance_year'=p_year::text loop
    formula:=formula||'+'||quote_literal(z.title)||'!T'||(z.h+mm);fee:=fee||'+'||quote_literal(z.title)||'!Q'||(z.h+mm);
   end loop;
   gr:=jsonb_set(gr,array[r::text,'AF'],jsonb_build_object('f',formula,'finance_locked',true));
   gr:=jsonb_set(gr,array[r::text,'Y'],(coalesce(gr->r::text->'Y','{}')-'v')||jsonb_build_object('f',fee,'finance_locked',true));
   -- Direct workshop receipts are counted once, using the existing accounting branch rule.
   select coalesce(sum(m.price_total),0) into workshop from public.stock_moves m left join public.sales_shifts sh on sh.id=m.shift_id
   where m.purchase_line_id is null and m.kind='receipt' and m.cancelled_at is null and coalesce(sh.branch_id,m.branch_id)=public.stock_workshop_id()
   and coalesce((sh.started_at at time zone 'Europe/Moscow')::date,(m.created_at at time zone 'Europe/Moscow')::date)>=yr
   and coalesce((sh.started_at at time zone 'Europe/Moscow')::date,(m.created_at at time zone 'Europe/Moscow')::date)<(yr+interval '1 month')::date;
   select workshop+coalesce(sum(qty*unit_price),0) into workshop from purchase_private.received_lines where branch_id=public.stock_workshop_id() and received_at>=(yr::timestamp at time zone 'Europe/Moscow') and received_at<((yr+interval '1 month') at time zone 'Europe/Moscow');
   workshop:=workshop+coalesce((pay->mm::text->>public.stock_workshop_id()::text)::numeric,0);
   if yr>=cutover then gr:=jsonb_set(gr,array[r::text,'AD'],(coalesce(gr->r::text->'AD','{}')-'f')||jsonb_build_object('v',workshop,'finance_locked',true));end if;
   formula:='B'||r||'-SUM(C'||r||':E'||r||')-SUM(N'||r||':AD'||r||')-AF'||r;
   gr:=jsonb_set(gr,array[r::text,'AE'],(coalesce(gr->r::text->'AE','{}')-'v')||jsonb_build_object('f',formula,'finance_locked',true));
  end loop;
  for mm in 2..32 loop c:=public.report_col_name(mm);gr:=jsonb_set(gr,array[gt::text,c],coalesce(gr->gt::text->c,'{}')||jsonb_build_object('f','SUM('||c||gf||':'||c||(gf+11)||')','finance_locked',true));end loop;
  d:=jsonb_set(g.data,'{rows}',gr)||jsonb_build_object('ncols',greatest(32,coalesce((g.data->>'ncols')::int,32)),'finance_year',p_year,'finance_header',gh,'finance_note','Мастерская: прямые расходы, закупки и зарплата мастерской, без повторного включения в расходы филиалов.');
  if d is distinct from g.data then update public.report_sheets set data=d,updated_at=now() where id=g.id;changes:=changes+1;end if;
 end if;
 return jsonb_build_object('updated_sheets',changes);
end $sync$;
revoke all on function public.report_sync_annual(integer) from public,anon;
grant execute on function public.report_sync_annual(integer) to authenticated;
notify pgrst,'reload schema';
CREATE OR REPLACE FUNCTION public.report_staff_view(p_shift_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c record; d record; v_sheet public.report_sheets; v_rows jsonb; v_mode text;
begin
  select * into c from public.report_shift_ctx(p_shift_id);
  select * into d from public.report_day_row(c.branch_id, c.day);
  select * into v_sheet from public.report_sheets where id=d.sheet_id;
  select mode into v_mode from public.report_fills where shift_id=p_shift_id;
  if v_mode is null then
    select mode into v_mode from public.report_fills where branch_id=c.branch_id and day=c.day order by updated_at desc limit 1;
  end if;
  select coalesce(jsonb_object_agg(k,v),'{}'::jsonb) into v_rows from jsonb_each(v_sheet.data->'rows') as r(k,v)
   where k::int between d.m_from and d.m_to;
  return jsonb_build_object('title',v_sheet.title,'month',to_char(c.day,'YYYY-MM'),'from',d.m_from,'to',d.m_to,'row',d.row_no,
    'mode',v_mode,'cols',to_jsonb(public.report_staff_cols(v_mode)),
    'past',to_jsonb(public.report_past_rows(d.sheet_id,d.m_from,d.row_no)),'past_cols',to_jsonb(public.report_staff_cols('manual')),
    'data',jsonb_build_object('report_kind','daily','ncols',v_sheet.data->'ncols','cols',v_sheet.data->'cols','styles',v_sheet.data->'styles',
      'merges',v_sheet.data->'merges','heights',v_sheet.data->'heights','rows',v_rows),
    'updated_at',v_sheet.updated_at);
end $function$
;
