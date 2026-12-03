-- Each completed addition is its own archive; files and link tokens are retained.
create table photo_private.upload_batches (
 id uuid primary key default gen_random_uuid(),
 order_id uuid not null references photo_private.orders(id),
 number integer not null check(number>0),
 created_at timestamptz not null default now(),
 comment text not null default '',
 unique(order_id,number), unique(id,order_id)
);
alter table photo_private.upload_batches enable row level security;
revoke all on photo_private.upload_batches from public,anon,authenticated;
alter table photo_private.files add column batch_id uuid;
alter table photo_private.files add foreign key(batch_id,order_id) references photo_private.upload_batches(id,order_id);
create index photo_files_batch on photo_private.files(order_id,batch_id,status);
-- Previously submitted files become archive 1, including a link that is already reopened.
insert into photo_private.upload_batches(order_id,number,created_at,comment)
 select id,1,completed_at,comment from photo_private.orders o where completed_at is not null
 and exists(select 1 from photo_private.files f where f.order_id=o.id and f.completed_at<=o.completed_at);
update photo_private.files f set batch_id=b.id from photo_private.upload_batches b
 where f.order_id=b.order_id and f.completed_at<=b.created_at;
-- Durable copy checkpoints avoid rechecking thousands of Disk files in one Edge request.
create table photo_private.delivery_copies (
 order_id uuid not null references photo_private.orders(id), snapshot text not null check(snapshot ~ '^[a-f0-9]{64}$'),
 file_id uuid not null references photo_private.files(id), primary key(order_id,snapshot,file_id)
);
alter table photo_private.delivery_copies enable row level security;
revoke all on photo_private.delivery_copies from public,anon,authenticated;
-- Apply limits to the new addition, not to the lifetime history of this permanent link.
do $$declare d text;begin
 d:=pg_get_functiondef('photo_private.api_before_crop(text,jsonb,uuid)'::regprocedure);
 if position('if n>=5000' in d)=0 then raise exception 'Unexpected photo reserve implementation';end if;
 d:=replace(d,'where order_id=o.id and status<>''skipped'';','where order_id=o.id and status<>''skipped'' and batch_id is null;');
 d:=replace(d,'Одна ссылка вмещает до 5000 фото и 4,5 ГБ. Для остальных сотрудник выдаст ещё одну ссылку','Одна загрузка вмещает до 5000 фото и 4,5 ГБ. Завершите её, затем добавьте остальные фото новым архивом');
 execute d;
end $$;
do $$begin execute replace(pg_get_functiondef('photo_private.api(text,jsonb,uuid)'::regprocedure),'FUNCTION photo_private.api(','FUNCTION photo_private.api_before_upload_batches(');end $$;
revoke all on function photo_private.api_before_upload_batches(text,jsonb,uuid) from public,anon,authenticated;
create or replace function photo_private.api(p_action text,p_data jsonb,p_actor uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare o photo_private.orders%rowtype; b photo_private.upload_batches%rowtype; m jsonb; r jsonb; n integer;
begin
 if coalesce(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'role','')<>'service_role' then raise sqlstate 'PT403' using message='Нет доступа';end if;
 if p_action not in('finish','manifest','delivery_files','delivery_progress','delivery_mark') then return photo_private.api_before_upload_batches(p_action,p_data,p_actor);end if;
 -- Existing API validates deleted links and locks the order against finish/remove/upload races.
 m:=photo_private.api_before_upload_batches('internal',p_data,p_actor);
 select * into o from photo_private.orders where id=(m->>'id')::uuid for update;
 if p_action in('delivery_progress','delivery_mark') then
  if coalesce(p_data->>'snapshot','') !~ '^[a-f0-9]{64}$' then raise exception 'Неверная версия архива';end if;
  if p_action='delivery_mark' then
   insert into photo_private.delivery_copies(order_id,snapshot,file_id)
    select o.id,p_data->>'snapshot',f.id from photo_private.files f where f.order_id=o.id and f.status='ready'
     and (p_data->>'batch_id' is null or f.batch_id=(p_data->>'batch_id')::uuid)
     and f.id in(select value::uuid from jsonb_array_elements_text(p_data->'file_ids')) on conflict do nothing;
  end if;
  return jsonb_build_object('file_ids',(select coalesce(jsonb_agg(file_id),'[]'::jsonb) from photo_private.delivery_copies where order_id=o.id and snapshot=p_data->>'snapshot'));
 end if;
 if p_action='finish' then
  m:=photo_private.api_before_upload_batches(p_action,p_data,p_actor);
  if exists(select 1 from photo_private.files where order_id=o.id and status='ready' and batch_id is null) then
   select coalesce(max(number),0)+1 into n from photo_private.upload_batches where order_id=o.id;
   insert into photo_private.upload_batches(order_id,number,comment) values(o.id,n,coalesce(p_data->>'comment','')) returning * into b;
   update photo_private.files set batch_id=b.id where order_id=o.id and status='ready' and batch_id is null;
  else
   select * into b from photo_private.upload_batches where order_id=o.id order by number desc limit 1;
   if found then update photo_private.upload_batches set comment=coalesce(p_data->>'comment','') where id=b.id;end if;
  end if;
  return m||jsonb_build_object('batch_id',b.id,'batch_number',b.number);
 elsif p_action='manifest' then
  m:=photo_private.api_before_upload_batches(p_action,p_data,p_actor);
  select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'number',x.number,'created_at',x.created_at,'comment',x.comment,'file_count',x.file_count) order by x.number desc),'[]'::jsonb) into r from (
   select bb.id,bb.number,bb.created_at,bb.comment,(select count(*) from photo_private.files f where f.batch_id=bb.id and f.order_id=o.id and f.status='ready') file_count from photo_private.upload_batches bb where bb.order_id=o.id
  )x;
  m:=jsonb_set(m,'{files}',(select coalesce(jsonb_agg(item||jsonb_build_object('batch_id',f.batch_id) order by x.n),'[]'::jsonb) from jsonb_array_elements(m->'files') with ordinality x(item,n) join photo_private.files f on f.id=(item->>'id')::uuid and f.order_id=o.id));
  return m||jsonb_build_object('archives',r,'unsubmitted_count',(select count(*) from photo_private.files where order_id=o.id and status='ready' and batch_id is null));
 elsif p_data->>'batch_id' is null then
  return photo_private.api_before_upload_batches(p_action,p_data,p_actor);
 end if;
 select * into b from photo_private.upload_batches where id=(p_data->>'batch_id')::uuid and order_id=o.id;
 if not found then raise sqlstate 'PT404' using message='Архив не найден в этой ссылке';end if;
 if exists(select 1 from photo_private.files f left join photo_private.renders rr on rr.id=f.render_id where f.order_id=o.id and f.batch_id=b.id and f.status<>'skipped' and (f.status='pending' or f.publish_until>now() or (f.crop_draft is not null and (f.render_id is null or f.crop_draft is distinct from rr.settings)))) then raise exception 'Дождитесь сохранения фотографий этого архива';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',f.id,'name',f.name,'group',g.label,'position',g.position,'render_id',f.render_id,'path',case when f.render_id is not null then rr.path else f.path end,'size',case when f.render_id is not null then rr.size else f.size end,'cropped',f.render_id is not null) order by g.position,f.created_at,f.id),'[]'::jsonb) into r from photo_private.files f join photo_private.groups g on g.id=f.group_id left join photo_private.renders rr on rr.id=f.render_id where f.order_id=o.id and f.batch_id=b.id and f.status='ready';
 return jsonb_build_object('id',o.id,'batch_id',b.id,'batch_number',b.number,'created_at',b.created_at,'comment',b.comment,'order_number',o.order_number,'files',r);
end $$;
revoke all on function photo_private.api(text,jsonb,uuid) from public,anon,authenticated;
grant execute on function photo_private.api(text,jsonb,uuid) to service_role;
notify pgrst,'reload schema';
