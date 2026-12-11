-- Explicit, single-use approval; never expose this schema through the API.
create schema if not exists telegram_access_private;
revoke all on schema telegram_access_private from public, anon, authenticated;
create table telegram_access_private.approvals (
 username text primary key, source_chat_id bigint not null,
 bound_chat_id bigint unique, activated_at timestamptz
);
alter table telegram_access_private.approvals enable row level security;
insert into telegram_access_private.approvals(username,source_chat_id)
 values ('ansty2001',5583349777);
create table telegram_access_private.reminder_copies (
 source_id bigint references public.personal_reminders(id) on delete cascade,
 target_chat_id bigint not null,
 copy_id bigint unique references public.personal_reminders(id) on delete cascade,
 primary key(source_id,target_chat_id)
);
alter table telegram_access_private.reminder_copies enable row level security;
create function telegram_access_private.sync_reminders() returns trigger
language plpgsql security definer set search_path='' as $$
declare a record; c bigint;
begin
 if TG_OP='DELETE' then
  delete from public.personal_reminders where id in
   (select copy_id from telegram_access_private.reminder_copies where source_id=old.id);
  return old;
 end if;
 for a in select * from telegram_access_private.approvals
  where bound_chat_id is not null and source_chat_id=new.chat_id loop
  select copy_id into c from telegram_access_private.reminder_copies
   where source_id=new.id and target_chat_id=a.bound_chat_id;
  if c is null then
   insert into public.personal_reminders(chat_id,remind_at,text,active,schedule_kind,schedule_day)
    values(a.bound_chat_id,new.remind_at,new.text,new.active,new.schedule_kind,new.schedule_day) returning id into c;
   insert into telegram_access_private.reminder_copies values(new.id,a.bound_chat_id,c);
  else
   update public.personal_reminders set remind_at=new.remind_at,text=new.text,active=new.active,
    schedule_kind=new.schedule_kind,schedule_day=new.schedule_day where id=c;
  end if;
 end loop;
 return new;
end $$;
create trigger telegram_reminder_mirror after insert or update on public.personal_reminders
 for each row execute function telegram_access_private.sync_reminders();
create trigger telegram_reminder_mirror_delete before delete on public.personal_reminders
 for each row execute function telegram_access_private.sync_reminders();
create function public.telegram_register_recipient(p_chat_id bigint,p_username text) returns boolean
language plpgsql security definer set search_path='' as $$
declare a telegram_access_private.approvals; r record; c bigint;
begin
 if p_chat_id is null or p_chat_id<=0 then return false; end if;
 select * into a from telegram_access_private.approvals
  where username=lower(trim(leading '@' from p_username)) for update;
 if not found or (a.bound_chat_id is not null and a.bound_chat_id<>p_chat_id) then return false; end if;
 if a.bound_chat_id is not null then return false; end if;
 update telegram_access_private.approvals set bound_chat_id=p_chat_id,activated_at=now() where username=a.username;
 insert into public.report_recipients(chat_id,name,active) values(p_chat_id,'@'||a.username,true)
  on conflict(chat_id) do update set active=true;
 for r in select * from public.personal_reminders where chat_id=a.source_chat_id loop
  insert into public.personal_reminders(chat_id,remind_at,text,active,schedule_kind,schedule_day)
   values(p_chat_id,r.remind_at,r.text,r.active,r.schedule_kind,r.schedule_day) returning id into c;
  insert into telegram_access_private.reminder_copies values(r.id,p_chat_id,c);
 end loop;
 return true;
end $$;
revoke all on all functions in schema telegram_access_private from public,anon,authenticated;
revoke all on function public.telegram_register_recipient(bigint,text) from public,anon,authenticated;
grant execute on function public.telegram_register_recipient(bigint,text) to service_role;
