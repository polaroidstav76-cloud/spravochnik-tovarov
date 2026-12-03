begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
do $$
declare a uuid;bid bigint;o jsonb;g jsonb;m jsonb;b1 uuid;b2 uuid;f1 uuid:=gen_random_uuid();f2 uuid:=gen_random_uuid();f3 uuid:=gen_random_uuid();t text;op uuid:=gen_random_uuid();denied bool;
begin
 select user_id into a from staff_accounts where active and role='admin' limit 1;select branch_id into bid from photo_private.branches limit 1;
 o:=photo_links_api('create',jsonb_build_object('phone','79000000001','branch_id',bid,'request_id',gen_random_uuid()),a);t:=o->>'token';
 perform photo_links_api('mode',jsonb_build_object('token',t,'mode','same'));g:=photo_links_api('group',jsonb_build_object('token',t));
 perform photo_links_api('reserve',jsonb_build_object('token',t,'group_id',g->>'id','id',f1,'name','one.jpg','size',100));perform photo_links_api('complete_file',jsonb_build_object('token',t,'id',f1));
 m:=photo_links_api('finish',jsonb_build_object('token',t,'comment','First'));b1:=(m->>'batch_id')::uuid;assert b1 is not null;
 m:=photo_links_api('finish',jsonb_build_object('token',t));assert (m->>'batch_id')::uuid=b1,'retry must not create another archive';
 perform photo_links_api('reopen',jsonb_build_object('token',t));
 perform photo_links_api('remove_begin',jsonb_build_object('token',t,'id',f1,'operation_id',op));perform photo_links_api('remove_commit',jsonb_build_object('token',t,'id',f1,'operation_id',op));
 m:=photo_links_api('delivery_files',jsonb_build_object('token',t,'batch_id',b1));assert jsonb_array_length(m->'files')=0,'removed photo must never be copied';
 perform photo_links_api('reserve',jsonb_build_object('token',t,'group_id',g->>'id','id',f2,'name','two.jpg','size',200));perform photo_links_api('complete_file',jsonb_build_object('token',t,'id',f2));
 m:=photo_links_api('finish',jsonb_build_object('token',t,'comment','New photos'));b2:=(m->>'batch_id')::uuid;assert b2<>b1;assert m->>'batch_number'='2';
 m:=photo_links_api('manifest',jsonb_build_object('token',t));assert jsonb_array_length(m->'archives')=2;
 m:=photo_links_api('delivery_files',jsonb_build_object('token',t,'batch_id',b2));assert jsonb_array_length(m->'files')=1;assert m->'files'->0->>'id'=f2::text;
 insert into photo_private.files(id,order_id,group_id,name,size,path,status,batch_id) select gen_random_uuid(),(o->>'id')::uuid,(g->>'id')::uuid,'old.jpg',500000000,'disk:/fixture/'||x,'ready',b1 from generate_series(1,10)x;
 update photo_private.orders set created_at=now()-interval '40 days' where id=(o->>'id')::uuid;
 -- A later upload does not block downloading an older submitted batch.
 perform photo_links_api('reopen',jsonb_build_object('token',t));perform photo_links_api('reserve',jsonb_build_object('token',t,'group_id',g->>'id','id',f3,'name','three.jpg','size',300));
 m:=photo_links_api('delivery_files',jsonb_build_object('token',t,'batch_id',b2));assert jsonb_array_length(m->'files')=1;
 denied:=false;begin perform photo_links_api('delivery_files',jsonb_build_object('token',t,'batch_id',gen_random_uuid()));exception when sqlstate 'PT404' then denied:=true;end;assert denied;
 assert not has_table_privilege('anon','photo_private.upload_batches','select');assert not has_table_privilege('authenticated','photo_private.upload_batches','select');
 assert not has_function_privilege('anon','photo_private.api_before_upload_batches(text,jsonb,uuid)','execute');
 perform photo_links_api('delete_link',jsonb_build_object('id',o->>'id'),a);
 denied:=false;begin perform photo_links_api('delivery_files',jsonb_build_object('token',t,'batch_id',b2));exception when sqlstate 'PT404' then denied:=true;end;assert denied;
end $$;
rollback;
