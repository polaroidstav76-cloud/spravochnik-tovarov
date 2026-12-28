/* One authoritative gateway after migration. Legacy URLs are aliases, never fallback databases. */
(function(root){
 'use strict';
 const gateway='https://foto-26.ru/api/cloudshop',direct='https://tmxluzvymwldtxbaiekn.supabase.co';
 const key='sb_publishable_seHlOPu_cbFZOCmqG9UCzQ_9411endl';
 const nativeFetch=root.fetch.bind(root),routes=[gateway],sourceBases=[gateway,direct],failed=new Map();
 let current=null,validUntil=0,choosing=null;
 const quotaMessage='Доступ к базе временно ограничен: превышен лимит передачи данных Supabase. Администратору нужно проверить тариф и лимиты проекта.';
 const state={route:null,probes:{},lastError:''};
 async function probe(base){
  const c=new AbortController(),timer=setTimeout(()=>c.abort(),4500);
  try{const r=await nativeFetch(base+'/auth/v1/health',{headers:{apikey:key},cache:'no-store',signal:c.signal});if(!r.ok&&r.status!==402)throw Error('HTTP '+r.status);state.probes[base]=r.status===402?'HTTP 402':'ok';return base;}
  catch(e){state.probes[base]=e.name==='AbortError'?'timeout':String(e.message||e);throw e;}finally{clearTimeout(timer);}
 }
 async function choose(){
  if(current&&Date.now()<validUntil)return current;
  if(choosing)return choosing;
  let candidates=routes.filter(r=>(failed.get(r)||0)<Date.now());if(!candidates.length)candidates=routes;
  choosing=Promise.any(candidates.map(probe)).then(base=>{current=base;validUntil=Date.now()+120000;state.route=base;state.lastError='';if(root.dispatchEvent&&root.CustomEvent)root.dispatchEvent(new root.CustomEvent('cloudshop:network-route'));return base;}).catch(()=>{state.lastError='Не удалось связаться с сервером Клаудшопа. Проверьте соединение и повторите.';throw new TypeError('Network unavailable: '+state.lastError);}).finally(()=>{choosing=null;});
  return choosing;
 }
 async function request(input,init={}){
  const url=typeof input==='string'?input:input instanceof URL?input.href:input.url;
  const from=sourceBases.find(base=>url.startsWith(base+'/'));
  if(!from)return nativeFetch(input,init);
  const base=await choose(),target=base+url.slice(from.length);
  const control=new AbortController(),external=init.signal||(typeof input==='object'&&input.signal)||null,abort=()=>control.abort(external?.reason);
  if(external?.aborted)abort();else external?.addEventListener('abort',abort,{once:true});
  const ms=url.includes('/auth/v1/')?15000:url.includes('/storage/')||url.includes('/functions/')?120000:60000;
  const timer=setTimeout(()=>control.abort(),ms);
  try{
   const response=await nativeFetch(typeof input==='object'&&!(input instanceof URL)?new Request(target,input):target,{...init,signal:control.signal});
   if(response.status===402){
    const body=await response.clone().json().catch(()=>null);
    if(/exceed_.*quota/.test(String(body?.message||''))){
     state.lastError=quotaMessage;
     return new Response(JSON.stringify({...body,message:quotaMessage,msg:quotaMessage,error_description:quotaMessage,error_code:'project_quota_exceeded'}),{status:402,headers:{'Content-Type':'application/json'}});
    }
   }
   return response;
  }
  catch(e){if(!external?.aborted){failed.set(base,Date.now()+30000);current=null;validUntil=0;state.lastError=e.name==='AbortError'?'Сервер не ответил вовремя. Повторите действие.':'Соединение прервалось. Повторите действие.';}throw e;}
  finally{clearTimeout(timer);external?.removeEventListener('abort',abort);}
 }
 root.CloudshopNetwork={fetch:request,choose,base:()=>current||gateway,status:()=>JSON.parse(JSON.stringify(state))};
})(typeof globalThis!=='undefined'?globalThis:this);
