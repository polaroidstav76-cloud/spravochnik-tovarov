-- Scheduled dispatch reminders for all logged-in staff; keep the existing VPN warning.
create or replace function print_private.vpn_list(p_shift_id bigint) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare branch_name text;
begin
 if auth.uid() is null or not public.is_staff() then raise sqlstate 'PT403' using message='Требуется вход';end if;
 select b.name into branch_name from public.sales_shifts s join public.sales_branches b on b.id=s.branch_id where s.id=p_shift_id and s.status='open';
 return coalesce((select jsonb_agg(x.item order by x.due_at,x.kind) from (
  select v.due_at,'scheduled' kind,jsonb_build_object('id','scheduled:'||v.source_device::text||':'||v.direction||':'||v.due_at::text,'kind','scheduled','direction',v.direction,'due_at',v.due_at,'until',v.due_at,'review_required',coalesce(branch_name='Тухачевского 26/4',false)) item
  from print_private.vpn_slots v join print_private.devices d on d.id=v.source_device and d.active where now()>=v.due_at-interval '30 minutes' and now()<v.due_at
  union all
  select v.due_at,'vpn',jsonb_build_object('id','vpn:'||v.source_device::text||':'||v.direction||':'||v.due_at::text,'kind','vpn','direction',v.direction,'due_at',v.due_at,'until',v.due_at+interval '15 minutes')
  from print_private.vpn_slots v join print_private.devices d on d.id=v.source_device and d.active where branch_name='Тухачевского 26/10' and now()>=v.due_at-interval '15 minutes' and now()<v.due_at+interval '15 minutes'
 )x),'[]'::jsonb);
end $$;
do $$declare def text;begin
 def:=pg_get_functiondef('print_private.vpn_publish(text,jsonb)'::regprocedure);
 def:=replace(def,'jsonb_array_length(p_payload->''slots'')>16','jsonb_array_length(p_payload->''slots'')>256');
 execute def;
end $$;
