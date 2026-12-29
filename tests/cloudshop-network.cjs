const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const source=fs.readFileSync(require('node:path').join(__dirname,'../cloudshop-network.js'),'utf8');
const gateway='https://foto-26.ru/api/cloudshop',direct='https://tmxluzvymwldtxbaiekn.supabase.co';
function fixture(fetch){const env={fetch,Request,Response,URL,AbortController,setTimeout,clearTimeout,console};vm.createContext(env);vm.runInContext(source,env);return env.CloudshopNetwork;}
(async()=>{
 let writes=[];
 const a=fixture(async(url,init={})=>{url=String(url);if(url.startsWith(direct))throw Error('must never contact former database');if(url.endsWith('/health'))return Response.json({ok:true});writes.push({url,init});return Response.json({ok:true});});
 await a.fetch(direct+'/rest/v1/rpc/sales_create_sale',{method:'POST',headers:{Authorization:'Bearer staff-session'},body:'{"order":1}'});
 assert.equal(writes.length,1);assert.equal(writes[0].url,gateway+'/rest/v1/rpc/sales_create_sale');assert.equal(writes[0].init.headers.Authorization,'Bearer staff-session');assert.equal(writes[0].init.body,'{"order":1}');
 let posts=0;const b=fixture(async(url,init={})=>{if(String(url).endsWith('/health')){if(String(url).startsWith(direct))throw TypeError('blocked');return Response.json({ok:true});}posts++;throw TypeError('response lost');});
 await assert.rejects(b.fetch(gateway+'/rest/v1/rpc/sales_create_sale',{method:'POST',body:'{}'}));assert.equal(posts,1,'never resend a financial write automatically');
 let calls=[];const c=fixture(async(url,init)=>{calls.push(String(url));return new Response('file');});await c.fetch('https://upload.disk.yandex.net/file',{method:'PUT',body:'photo'});assert.deepEqual(calls,['https://upload.disk.yandex.net/file']);
 const d=fixture(async()=>{throw TypeError('no network')});assert.equal(await d.choose(),gateway,'choosing the only route must not require a separate network probe');await assert.rejects(d.fetch(gateway+'/auth/v1/token',{method:'POST',body:'{}'}),/Network unavailable/);
 let loginCalls=[];const mobile=fixture(async(url)=>{loginCalls.push(String(url));if(String(url).endsWith('/health'))throw TypeError('health unavailable');return Response.json({error_code:'invalid_credentials'},{status:400});});
 assert.equal((await mobile.fetch(gateway+'/auth/v1/token?grant_type=password',{method:'POST',body:'{}'})).status,400);assert.deepEqual(loginCalls,[gateway+'/auth/v1/token?grant_type=password'],'send login directly even if a health endpoint is unavailable');
 let quotaPosts=0;
 const quota=fixture(async(url)=>{if(!String(url).endsWith('/health'))quotaPosts++;return Response.json({message:'Service restricted: exceed_cached_egress_quota'},{status:402});});
 const limited=await quota.fetch(gateway+'/auth/v1/token?grant_type=password',{method:'POST',body:'{}'});
 assert.equal(limited.status,402);assert.match((await limited.json()).message,/превышен лимит/);assert.equal(quotaPosts,1);
 assert.match(quota.status().lastError,/Supabase/);
 const other402=fixture(async()=>Response.json({message:'Other billing error'},{status:402}));
 assert.equal((await (await other402.fetch(gateway+'/auth/v1/token')).json()).message,'Other billing error');
 const attempted=[];const isolated=fixture(async(url)=>{attempted.push(String(url));if(String(url).startsWith(gateway))throw TypeError('gateway down');return Response.json({ok:true});});await assert.rejects(isolated.fetch(direct+'/rest/v1/rpc/sales_create_sale',{method:'POST',body:'{}'}),/Network unavailable/);assert(attempted.every(url=>url.startsWith(gateway)),'gateway outage must not write to former database');
 console.log('PASS authoritative gateway, user authorization and body preserved, no duplicate writes, external uploads unchanged, total outage handled');
})().catch(e=>{console.error(e);process.exit(1)});
