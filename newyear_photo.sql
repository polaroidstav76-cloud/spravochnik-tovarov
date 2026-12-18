alter table public.sales add column if not exists newyear_photo_status text
 check(newyear_photo_status in ('ok','no_photo'));
create schema if not exists newyear_private;
revoke all on schema newyear_private from public,anon,authenticated;
create or replace function newyear_private.capture_choice() returns trigger
language plpgsql set search_path='' as $$
declare choice text;
begin
 choice:=substring(coalesce(new.comment,'') from '\[\[NYAI2026:(ok|no_photo)\]\]');
 if choice is not null then
  new.comment:=nullif(btrim(regexp_replace(new.comment,'\s*\[\[NYAI2026:(ok|no_photo)\]\]','','g')),'');
  if new.total>500 and (new.created_at at time zone 'Europe/Moscow')::date between date '2026-12-18' and date '2026-12-31' then
   new.newyear_photo_status:=choice;
   new.comment:=concat_ws(E'\n',new.comment,case choice when 'ok' then '🎄 ИИ фото: ОК' else '🎄 Фото для обработки нет' end);
  end if;
 end if;
 return new;
end $$;
revoke all on function newyear_private.capture_choice() from public,anon,authenticated;
create trigger newyear_photo_choice before insert on public.sales
 for each row execute function newyear_private.capture_choice();
-- Preserve the actual deployed report and all existing warning logic.
do $migration$
declare definition text;
begin
 select pg_get_functiondef('public.daily_report_text(date)'::regprocedure) into definition;
 if position('Новогоднее ИИ фото' in definition)=0 then
  definition:=replace(definition,'  return out;', $addition$
  if d between date '2026-12-18' and date '2026-12-31' then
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
  return out;
$addition$);
  execute definition;
 end if;
end $migration$;
