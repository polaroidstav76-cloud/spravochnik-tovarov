-- Admin-only annual revenue warning. No changes to checkout or report totals.
create schema revenue_private;
revoke all on schema revenue_private from public,anon;
grant usage on schema revenue_private to authenticated;
create table revenue_private.limits(
 year integer primary key check(year between 2027 and 2100),
 limit_amount numeric(16,2) not null check(limit_amount>0 and limit_amount<=1000000000000),
 total_amount numeric(18,2) not null default 0,
 version integer not null default 1,
 reached_at timestamptz, acknowledged_at timestamptz, acknowledged_by uuid,
 updated_at timestamptz not null default now(),updated_by uuid
);
create table revenue_private.entries(sale_id bigint primary key,year integer not null references revenue_private.limits(year),amount numeric(16,2) not null check(amount>=0));
create index annual_revenue_entries_year_idx on revenue_private.entries(year);
alter table revenue_private.limits enable row level security;
alter table revenue_private.entries enable row level security;
revoke all on revenue_private.limits,revenue_private.entries from public,anon,authenticated;
create policy no_client_access on revenue_private.limits for all to anon,authenticated using(false) with check(false);
create policy no_client_access on revenue_private.entries for all to anon,authenticated using(false) with check(false);
insert into revenue_private.limits(year,limit_amount) values(2027,9000000);
-- Shared lock serializes the small counter with configuration/backfill. No annual SUM per sale.
create function revenue_private.sync_sale(p_id bigint,p_sale public.sales) returns void language plpgsql security definer set search_path='' as $$
declare previous revenue_private.entries;yr integer;amt numeric:=0;
begin
 yr:=extract(year from p_sale.created_at at time zone 'Europe/Moscow')::integer;
 if not exists(select 1 from revenue_private.entries where sale_id=p_id) and not exists(select 1 from revenue_private.limits where year=yr) then return;end if;
 perform pg_catalog.pg_advisory_xact_lock(202701,9000000);
 select * into previous from revenue_private.entries where sale_id=p_id;
 if p_sale.id is not null and p_sale.status in('completed','returned') and coalesce(p_sale.payment_status,'paid') not in('unpaid','cancelled') and p_sale.payment_method in('card','qr','link','bank_account','split') and p_sale.total>0
 and exists(select 1 from public.sales_branches b where b.id=p_sale.branch_id and not coalesce(b.is_test,false))
 and exists(select 1 from revenue_private.limits where year=yr) then amt:=round(p_sale.total,2);else yr:=null;end if;
 if previous.year is not distinct from yr and coalesce(previous.amount,0)=amt then return;end if;
 if previous.year is not null then
  update revenue_private.limits set total_amount=total_amount-previous.amount,updated_at=now() where year=previous.year;
  delete from revenue_private.entries where sale_id=p_id;
 end if;
 if yr is not null then
  insert into revenue_private.entries(sale_id,year,amount) values(p_id,yr,amt);
  update revenue_private.limits set total_amount=total_amount+amt,
   reached_at=case when reached_at is null and total_amount+amt>=limit_amount then clock_timestamp() else reached_at end,
   updated_at=now() where year=yr;
 end if;
end $$;
create function revenue_private.sale_changed() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if TG_OP='DELETE' then perform revenue_private.sync_sale(old.id,null);return old;end if;
 perform revenue_private.sync_sale(new.id,new);return new;
end $$;
create trigger annual_revenue_sale_insert after insert on public.sales for each row execute function revenue_private.sale_changed();
create trigger annual_revenue_sale_update after update of total,payment_method,payment_status,status,created_at,branch_id on public.sales for each row execute function revenue_private.sale_changed();
create trigger annual_revenue_sale_delete after delete on public.sales for each row execute function revenue_private.sale_changed();
create function revenue_private.branch_changed() returns trigger language plpgsql security definer set search_path='' as $$
declare s public.sales;
begin
 if old.is_test is not distinct from new.is_test then return new;end if;
 perform pg_catalog.pg_advisory_xact_lock(202701,9000000);
 for s in select * from public.sales where branch_id=new.id loop perform revenue_private.sync_sale(s.id,s);end loop;
 return new;
end $$;
create trigger annual_revenue_branch_update after update of is_test on public.sales_branches for each row execute function revenue_private.branch_changed();
-- Backfill only configured years, including sales subsequently returned. Refund records are not subtracted.
insert into revenue_private.entries(sale_id,year,amount)
 select s.id,l.year,round(s.total,2) from public.sales s join public.sales_branches b on b.id=s.branch_id and not coalesce(b.is_test,false)
 join revenue_private.limits l on s.created_at >= (make_date(l.year,1,1)::timestamp at time zone 'Europe/Moscow') and s.created_at < (make_date(l.year+1,1,1)::timestamp at time zone 'Europe/Moscow')
 where s.status in('completed','returned') and coalesce(s.payment_status,'paid') not in('unpaid','cancelled') and s.payment_method in('card','qr','link','bank_account','split') and s.total>0;
update revenue_private.limits l set total_amount=(select coalesce(sum(amount),0) from revenue_private.entries where year=l.year);
update revenue_private.limits set reached_at=now() where total_amount>=limit_amount;
create function revenue_private.api(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare yr integer;lim numeric;existing revenue_private.limits;changed boolean;current_year integer:=extract(year from now() at time zone 'Europe/Moscow')::integer;
begin
 if auth.uid() is null or not public.is_admin() then raise sqlstate 'PT403' using message='Доступно только администратору';end if;
 if p_action not in('status','set','ack') or p_action is null then raise exception 'Неизвестное действие';end if;
 if p_action in('set','ack') then
  yr:=(p_data->>'year')::integer;if yr is null or yr not between 2027 and 2100 then raise exception 'Укажите год начиная с 2027';end if;
  perform pg_catalog.pg_advisory_xact_lock(202701,9000000);
  select * into existing from revenue_private.limits where year=yr for update;
  if p_action='ack' then
   if existing.year is null or existing.reached_at is null or yr>current_year then raise exception 'Предупреждение не найдено';end if;
   if (p_data->>'version')::integer is distinct from existing.version then raise exception 'Лимит изменился. Проверьте новое предупреждение';end if;
   update revenue_private.limits set acknowledged_at=coalesce(acknowledged_at,now()),acknowledged_by=coalesce(acknowledged_by,auth.uid()) where year=yr;
  else
   lim:=(p_data->>'limit')::numeric;if lim is null or lim not between 1 and 1000000000000 or lim<>round(lim,2) then raise exception 'Укажите положительный лимит в рублях, не более двух знаков после запятой';end if;
   changed:=existing.year is null or existing.limit_amount<>lim;
   insert into revenue_private.limits(year,limit_amount,updated_by) values(yr,lim,auth.uid()) on conflict(year) do update set limit_amount=excluded.limit_amount,version=revenue_private.limits.version+case when changed then 1 else 0 end,updated_at=now(),updated_by=auth.uid();
   delete from revenue_private.entries where year=yr;
   insert into revenue_private.entries(sale_id,year,amount) select s.id,yr,round(s.total,2) from public.sales s join public.sales_branches b on b.id=s.branch_id and not coalesce(b.is_test,false)
    where s.created_at >= (make_date(yr,1,1)::timestamp at time zone 'Europe/Moscow') and s.created_at < (make_date(yr+1,1,1)::timestamp at time zone 'Europe/Moscow')
    and s.status in('completed','returned') and coalesce(s.payment_status,'paid') not in('unpaid','cancelled') and s.payment_method in('card','qr','link','bank_account','split') and s.total>0;
   update revenue_private.limits set total_amount=(select coalesce(sum(amount),0) from revenue_private.entries where year=yr) where year=yr;
   update revenue_private.limits set reached_at=case when changed then case when total_amount>=limit_amount then now() end else coalesce(reached_at,case when total_amount>=limit_amount then now() end) end,
    acknowledged_at=case when changed then null else acknowledged_at end,acknowledged_by=case when changed then null else acknowledged_by end where year=yr;
  end if;
 end if;
 return jsonb_build_object('current_year',current_year,'limits',coalesce((select jsonb_agg(to_jsonb(l)||jsonb_build_object('pending',l.year<=current_year and l.reached_at is not null and l.acknowledged_at is null) order by l.year) from revenue_private.limits l),'[]'::jsonb));
end $$;
create function public.sales_annual_revenue_alert(p_action text default 'status',p_data jsonb default '{}') returns jsonb language sql security invoker set search_path='' as $$select revenue_private.api(p_action,p_data)$$;
revoke all on all functions in schema revenue_private from public,anon,authenticated;
grant execute on function revenue_private.api(text,jsonb) to authenticated;
revoke all on function public.sales_annual_revenue_alert(text,jsonb) from public,anon;
grant execute on function public.sales_annual_revenue_alert(text,jsonb) to authenticated;
notify pgrst,'reload schema';
