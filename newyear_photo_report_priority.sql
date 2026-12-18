-- Keep campaign counts ahead of the long diagnostic section (Telegram truncates old reports).
do $move$
declare definition text; block text:=$campaign$  if d between date '2026-12-18' and date '2026-12-31' then
   out:=out||E'\n\n🎄 <b>Новогоднее ИИ фото</b>';
   for r in select b.name,
    count(s.id) filter(where s.newyear_photo_status='ok') yes_count,
    count(s.id) filter(where s.newyear_photo_status='no_photo') no_count
    from public.sales_branches b left join public.sales s on s.branch_id=b.id
      and s.created_at>=t0 and s.created_at<t1 and s.status='completed'
    where b.is_active and not b.is_test and not b.is_workshop group by b.id,b.name order by b.name
   loop
    out:=out||E'\n• '||rep_esc(r.name)||': ОК — '||r.yes_count||', фото для обработки нет — '||r.no_count;
   end loop;
  end if;
$campaign$;
begin
 select replace(pg_get_functiondef('public.daily_report_text(date)'::regprocedure),E'\r','') into definition;
 if position(block in definition)=0 then raise exception 'Campaign block missing'; end if;
 definition:=replace(definition,block,'');
 definition:=replace(definition,'  select coalesce(sum(total),0), count(*) into rev, cnt from public.sales',block||E'\n  select coalesce(sum(total),0), count(*) into rev, cnt from public.sales');
 execute definition;
end $move$;
