CREATE OR REPLACE FUNCTION public.stock_actor(p_shift_id bigint, p_person_id bigint, OUT is_admin boolean, OUT branch_id bigint, OUT person_name text)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  is_admin:=public.is_admin();
  select s.branch_id, coalesce(pp.name,e.name) into branch_id, person_name
    from public.sales_shift_employees se join public.sales_employees e on e.id=se.employee_id
    join public.sales_shifts s on s.id=se.shift_id left join public.sales_people pp on pp.id=e.person_id
    where se.shift_id=p_shift_id and e.person_id=p_person_id and s.status='open' limit 1;
  if branch_id is null and not is_admin then raise exception 'Откройте смену: складские операции делает сотрудник смены или администратор'; end if;
  if is_admin and person_name is null then person_name:='Администратор'; end if;
end $function$
;
CREATE OR REPLACE FUNCTION public.stock_redo_item(p_item_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare it record; v_branch bigint;
begin
  select branch_id into v_branch from public.stock_moves where sale_item_id=p_item_id and kind='sale' and cancelled_at is null and branch_id<>coalesce(public.stock_workshop_id(),0) and material_id not in (select id from public.stock_materials where store_branch_id is not null) order by id limit 1;
  update public.stock_moves set cancelled_at=now() where sale_item_id=p_item_id and kind='sale' and cancelled_at is null;
  select i.*, s.branch_id sale_branch, s.status sale_status, s.created_at sale_at into it
    from public.sale_items i join public.sales s on s.id=i.sale_id where i.id=p_item_id;
  if not found or it.sale_status='deleted' or it.catalog_id is null or public.is_test_branch(coalesce(v_branch,it.sale_branch)) or public.is_test_branch(it.sale_branch) then return; end if;
  insert into public.stock_moves(material_id,branch_id,qty,kind,sale_id,sale_item_id,created_at)
  select n.material_id, case when m.in_workshop then public.stock_workshop_id() when m.store_branch_id is not null then m.store_branch_id else coalesce(v_branch,it.sale_branch) end, -(case when n.per_line then n.qty else n.qty*it.quantity end), 'sale', it.sale_id, it.id, coalesce(it.sale_at,now())
  from public.stock_norms n join public.stock_materials m on m.id=n.material_id where n.catalog_id=it.catalog_id and n.active and not m.no_track and cardinality(m.var_sizes)+cardinality(m.var_colors)=0 and coalesce(it.quantity,0)<>0;
  insert into public.stock_moves(material_id,branch_id,qty,kind,sale_id,sale_item_id,created_at)
  select m.id, case when m.in_workshop then public.stock_workshop_id() when m.store_branch_id is not null then m.store_branch_id else coalesce(v_branch,it.sale_branch) end, -it.quantity*coalesce((select n.qty from public.stock_norms n where n.material_id=m.parent_id and n.catalog_id=it.catalog_id and n.active limit 1),1), 'sale', it.sale_id, it.id, coalesce(it.sale_at,now())
  from public.stock_materials m where m.id=it.variant_material_id and coalesce(it.quantity,0)<>0;
end $function$
;
CREATE OR REPLACE FUNCTION public.stock_state(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object('workshop',(select jsonb_build_object('id',id,'name',name) from public.sales_branches where is_workshop order by id limit 1),
    'materials',(select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'name',m.name,'unit',m.unit,'min_qty',m.min_qty,'comment',m.comment,'purchase_code',m.purchase_code,'in_workshop',m.in_workshop,'store_branch_id',m.store_branch_id,'archived',m.archived,'pack_qty',m.pack_qty,'pack_price',m.pack_price,'per_sale_qty',m.per_sale_qty,'is_active',m.is_active,'no_track',m.no_track,'parent_id',m.parent_id,'var_size',m.var_size,'var_color',m.var_color,'var_sizes',m.var_sizes,'var_colors',m.var_colors,'variant_catalog_id',m.variant_catalog_id,
        'norms',(select coalesce(jsonb_agg(jsonb_build_object('catalog_id',n.catalog_id,'qty',n.qty,'per_line',n.per_line,'name',c.name) order by c.name),'[]')
                 from public.stock_norms n join public.sales_catalog c on c.id=n.catalog_id where n.material_id=m.id and n.active)) order by m.name),'[]') from public.stock_materials m),
    'balances',(select coalesce(jsonb_agg(jsonb_build_object('m',material_id,'b',branch_id,'q',q)),'[]')
                from (select material_id,branch_id,sum(qty) q from public.stock_moves where cancelled_at is null group by 1,2) x),
    'usage',(select coalesce(jsonb_agg(jsonb_build_object('m',material_id,'b',branch_id,'q',q)),'[]')
             from (select material_id,branch_id,-sum(qty) q from public.stock_moves where cancelled_at is null and kind in ('sale','writeoff') and created_at>=now()-make_interval(days=>greatest(p_days,1)) group by 1,2) x)
  );
$function$
;
