-- Large frames from completed admin purchases always arrive at their central warehouse.
create or replace function inventory_private.route_urgent_receipt() returns trigger language plpgsql security definer set search_path='' as $$
declare dest bigint;
begin
 if new.kind<>'receipt' or new.purchase_line_id is null or coalesce(current_setting('purchase.receiving_write',true),'')<>'1' then return new;end if;
 select m.store_branch_id into dest from public.stock_materials m where m.id=new.material_id and m.order_stock_watch and lower(m.name) ~ '^(фоторамк|рамк)' and m.store_branch_id is not null;
 if dest is null then
 select case when m.in_workshop then public.stock_workshop_id() when m.store_branch_id is not null then m.store_branch_id else u.storage_branch_id end into dest
 from purchase_private.received_lines l join public.purchase_batches b on b.id=l.batch_id
 join inventory_private.urgent_links u on u.request_id=(b.lines->(l.position-1)->>'request_id')::bigint
 join public.stock_materials m on m.id=new.material_id where l.id=new.purchase_line_id;
 end if;
 if dest is not null then new.branch_id:=dest;new.comment:=coalesce(new.comment,'Закупка администратора')||' · приход на склад срочной заявки';end if;
 return new;
end $$;
