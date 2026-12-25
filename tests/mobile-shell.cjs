const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const source=fs.readFileSync(require('node:path').join(__dirname,'../cloudshop-sw.js'),'utf8');const base='https://polaroidstav76-cloud.github.io/spravochnik-tovarov/';
function fixture({cache,fetch}){const events={},env={URL,Request,Response,Headers,AbortController,console,fetch,caches:cache,setTimeout:(fn,ms)=>setTimeout(fn,Math.min(ms,25)),clearTimeout,self:{registration:{scope:base},skipWaiting:async()=>{},clients:{claim:async()=>{}},addEventListener:(name,fn)=>events[name]=fn}};vm.createContext(env);vm.runInContext(source,env);return async(url=base,method='GET')=>{let dispatching=true,response;const jobs=[];events.fetch({request:new Request(url,{method}),waitUntil:p=>{assert(dispatching,'waitUntil must run during dispatch');jobs.push(p)},respondWith:p=>response=p});dispatching=false;if(!response)return {ignored:true};const r=await response;await Promise.allSettled(jobs);return {r};};}
(async()=>{
 const html=()=>new Response('<h1>Staff login</h1>',{headers:{'content-type':'text/html'}});
 let run=fixture({cache:{open:async()=>{throw Error('Storage unavailable')}},fetch:async()=>html()});assert.equal(await (await run()).r.text(),'<h1>Staff login</h1>');
 run=fixture({cache:{open:async()=>({match:async()=>undefined,put:async()=>{throw Error('QuotaExceededError')}})},fetch:async()=>html()});assert.equal((await run()).r.status,200);
 run=fixture({cache:{open:async()=>new Promise(()=>{})},fetch:async()=>html()});assert.equal((await run()).r.status,200);
 const cached=()=>new Response('<h1>Last good</h1>');run=fixture({cache:{open:async()=>({match:async()=>cached(),put:async()=>{}})},fetch:async()=>new Response(new ReadableStream({start(c){setTimeout(()=>{c.enqueue(new TextEncoder().encode('<h1>Slow replacement</h1>'));c.close()},80)}}))});assert.equal(await (await run()).r.text(),'<h1>Last good</h1>');
 run=fixture({cache:{open:async()=>({match:async()=>cached()})},fetch:async()=>{throw Error('offline')}});assert.equal(await (await run()).r.text(),'<h1>Last good</h1>');assert((await run('https://foto-26.ru/api/cloudshop/rest/v1/sales')).ignored);assert((await run(base+'sale.js','POST')).ignored);
 run=fixture({cache:{open:async()=>{throw Error('disabled')}},fetch:async()=>{throw Error('offline')}});assert.equal((await run()).r.status,503);
 console.log('PASS mobile shell: unavailable/full/hanging storage, synchronous worker lifetime, partial transfer fallback, offline copy, API and writes excluded');
})().catch(e=>{console.error(e);process.exit(1)});
