-- Photo on documents and New Year ornaments qualify at any order amount.
create or replace function newyear_private.capture_choice() returns trigger
language plpgsql set search_path='' as $$
declare choice text; any_amount boolean;
begin
 choice:=substring(coalesce(new.comment,'') from '\[\[NYAI2026:(ok|no_photo)(?::any)?\]\]');
 any_amount:=coalesce(new.comment,'') ~ '\[\[NYAI2026:(ok|no_photo):any\]\]';
 if choice is not null then
  new.comment:=nullif(btrim(regexp_replace(new.comment,'\s*\[\[NYAI2026:(ok|no_photo)(?::any)?\]\]','','g')),'');
  if (new.total>500 or any_amount) and (new.created_at at time zone 'Europe/Moscow')::date between date '2026-12-18' and date '2026-12-31' then
   new.newyear_photo_status:=choice;
   new.comment:=concat_ws(E'\n',new.comment,case choice when 'ok' then '🎄 ИИ фото: ОК' else '🎄 Фото для обработки нет' end);
  end if;
 end if;
 return new;
end $$;
revoke all on function newyear_private.capture_choice() from public,anon,authenticated;
