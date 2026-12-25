const CACHE='cloudshop-public-shell-v1',base=new URL(self.registration.scope);
const rootKey=new URL('./',base).href;
const keyFor=url=>{const key=new URL(url);if(key.pathname===base.pathname+'index.html')key.pathname=base.pathname;if(key.pathname.endsWith('/')||key.pathname.endsWith('.html'))key.search='';return key.href;};
const publicFile=url=>url.origin===base.origin&&url.pathname.startsWith(base.pathname)&&(url.pathname===base.pathname||/\.(?:html|js|css|woff2?|ttf|svg|png|jpe?g|webp|ico|pdf)$/.test(url.pathname));
self.addEventListener('install',event=>event.waitUntil((async()=>{const r=await fetch(rootKey,{cache:'reload'});if(!r.ok||!(await r.clone().text()).includes('data-cloudshop-embedded'))throw Error('Incomplete shell');await (await caches.open(CACHE)).put(rootKey,r);await self.skipWaiting();})()));
self.addEventListener('activate',event=>event.waitUntil(self.clients.claim()));
self.addEventListener('fetch',event=>{
 const request=event.request,url=new URL(request.url);if(request.method!=='GET'||!publicFile(url))return;
 event.respondWith((async()=>{
  const cache=await caches.open(CACHE),key=keyFor(url),cached=await cache.match(key,{ignoreVary:true});
  const pending=fetch(request).then(async response=>{if(response.ok)await cache.put(key,response.clone());return response;});
  event.waitUntil(pending.then(()=>{}).catch(()=>{}));
  if(cached){const quick=await Promise.race([pending.catch(()=>null),new Promise(resolve=>setTimeout(()=>resolve(null),2500))]);return quick?.ok?quick:cached;}
  try{return await pending;}catch{return new Response('<!doctype html><meta charset="utf-8"><title>Нет связи</title><p>Не удалось загрузить страницу. Проверьте соединение и повторите.</p><button onclick="location.reload()">Повторить</button>',{status:503,headers:{'Content-Type':'text/html; charset=utf-8'}});}
 })());
});
