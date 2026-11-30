const {PGlite}=require('@electric-sql/pglite');const fs=require('fs');const assert=require('node:assert/strict');
(async()=>{const db=new PGlite();await db.exec(`create role anon;create role authenticated;create role service_role;create schema extensions;create function extensions.gen_random_bytes(integer) returns bytea language sql as $$select decode(repeat(replace(gen_random_uuid()::text,'-',''),2),'hex')::bytea$$;create table public.sales_branches(id bigint primary key,name text);insert into public.sales_branches values(1,'Тухачевского 26/10'),(2,'Тухачевского 26/4');create schema print_private;create table print_private.devices(id uuid primary key default gen_random_uuid(),branch_id bigint,role text,active boolean,token_hash text);insert into print_private.devices(branch_id,role,active,token_hash) values(1,'source',true,encode(sha256(convert_to(repeat('a',64),'UTF8')),'hex'));`);
await db.exec(fs.readFileSync('print_bot_failover.sql','utf8'));
// Test shim above supplies random bytes only in this isolated database.
// Production uses pgcrypto and enforces 32-character pair codes.
const call=async(a,t,p={})=>(await db.query('select public.print_runtime_api($1,$2,$3::jsonb) r',[a,t,JSON.stringify(p)])).rows[0].r;
const mustFail=async(f)=>{let failed=false;try{await f()}catch{failed=true}assert(failed)};
await mustFail(()=>call('create','bad'));await mustFail(()=>call('pulse','b'.repeat(64)));
// Return the exact requested bytes in the fixture, preserving real token lengths.
await db.exec(`create or replace function extensions.gen_random_bytes(integer) returns bytea language sql as $$select substring(decode(repeat(replace(gen_random_uuid()::text,'-',''),2),'hex') from 1 for $1)$$`);
const primary=await call('create','a'.repeat(64),{bot_id:123});const code=await call('code',primary.token);const backup=await call('join','',{code:code.code,bot_id:123});await mustFail(()=>call('join','',{code:code.code,bot_id:123}));
const pulse=(t,extra={})=>call('pulse',t,{bot_id:123,protocol:'1',...extra});let p=await pulse(primary.token);assert(p.active);assert(!(await pulse(backup.token)).active);
const snap={tables:{settings:[]},config:{}};let checkpoint=await call('checkpoint',primary.token,{epoch:p.epoch,revision:p.revision,snapshot:snap});await mustFail(()=>call('checkpoint',primary.token,{epoch:p.epoch,revision:0,snapshot:snap}));
await call('enqueue',backup.token,{key:'message:1:1',event:{kind:'message',id:1}});await call('enqueue',primary.token,{key:'message:1:1',event:{kind:'message',id:1}});assert.equal((await db.query('select count(*) n from print_runtime_private.events')).rows[0].n,1);
await db.exec(`update print_runtime_private.clusters set lease_until=now()-interval '1 second';update print_runtime_private.peers set last_seen=now()-interval '70 seconds' where role='primary'`);
let b=await pulse(backup.token);assert(b.active);assert(b.epoch>p.epoch);assert.deepEqual(b.snapshot,snap);await mustFail(()=>call('next',primary.token,{epoch:p.epoch}));
assert.equal((await call('next',backup.token,{epoch:b.epoch})).key,'message:1:1');checkpoint=await call('checkpoint',backup.token,{epoch:b.epoch,revision:b.revision,snapshot:snap,done:'message:1:1'});assert.equal(await call('next',backup.token,{epoch:b.epoch}),null);
// Primary returning must not steal a busy backup's lease, nor stop its renewal.
assert(!(await pulse(primary.token)).active);assert((await pulse(backup.token,{idle:false})).active);
const batch='c'.repeat(32);let mail=await call('mail_claim',backup.token,{epoch:b.epoch,revision:checkpoint.revision,snapshot:snap,batch});await mustFail(()=>call('mail_claim',backup.token,{epoch:b.epoch,revision:mail.revision,snapshot:snap,batch}));
await call('mail_result',backup.token,{batch,nonce:mail.nonce,status:'sent'});await mustFail(()=>call('resolve_mail',backup.token,{epoch:b.epoch,batch,received:false}));
assert(!(await pulse(backup.token,{idle:true})).active);p=await pulse(primary.token);assert(p.active);assert(p.jobs.some(j=>j.batch===batch&&j.status==='sent'));await mustFail(()=>call('checkpoint',primary.token,{epoch:p.epoch,revision:p.revision,snapshot:{}}));
console.log('PASS: authentication, branch pairing, single lease, busy renewal, idle handover, epoch/revision fencing, durable inbox, SMTP deduplication');await db.close();})().catch(e=>{console.error(e);process.exit(1)});
