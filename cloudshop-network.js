/* One authoritative gateway after migration. Legacy URLs are aliases, never fallback databases. */
(function(root){
 'use strict';
 const gateway='https://foto-26.ru/api/cloudshop',direct='https://tmxluzvymwldtxbaiekn.supabase.co';
 const nativeFetch=root.fetch.bind(root),sourceBases=[gateway,direct];
 let current=null;
 const quotaMessage='Доступ к базе временно ограничен: превышен лимит передачи данных Supabase. Администратору нужно проверить тариф и лимиты проекта.';
 const state={route:null,probes:{},lastError:''};
 async function choose(){
  // There is one authoritative server. A separate health request must never block
  // the actual login or sale, especially on a slow mobile connection.
  if(!current){current=gateway;state.route=gateway;state.lastError='';if(root.dispatchEvent&&root.CustomEvent)root.dispatchEvent(new root.CustomEvent('cloudshop:network-route'));}
  return gateway;
 }
 async function request(input,init={}){
  const url=typeof input==='string'?input:input instanceof URL?input.href:input.url;
  const from=sourceBases.find(base=>url.startsWith(base+'/'));
  if(!from)return nativeFetch(input,init);
  const base=await choose(),target=base+url.slice(from.length);
  const control=new AbortController(),external=init.signal||(typeof input==='object'&&input.signal)||null,abort=()=>control.abort(external?.reason);
  if(external?.aborted)abort();else external?.addEventListener('abort',abort,{once:true});
  const ms=url.includes('/auth/v1/')?30000:url.includes('/storage/')||url.includes('/functions/')?120000:60000;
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
  catch(e){if(!external?.aborted){current=null;state.lastError=e.name==='AbortError'?'Сервер не ответил вовремя. Повторите действие.':'Не удалось связаться с сервером Клаудшопа. Проверьте соединение и повторите.';if(e.name!=='AbortError')throw new TypeError('Network unavailable: '+state.lastError);}throw e;}
  finally{clearTimeout(timer);external?.removeEventListener('abort',abort);}
 }
 root.CloudshopNetwork={fetch:request,choose,base:()=>current||gateway,status:()=>JSON.parse(JSON.stringify(state))};
})(typeof globalThis!=='undefined'?globalThis:this);
