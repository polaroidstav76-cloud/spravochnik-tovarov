/* Cache is optional. Storage failures must never turn a healthy network response into a blank page. */
const CACHE='cloudshop-public-shell-v1',base=new URL(self.registration.scope),rootKey=new URL('./',base).href;
const keyFor=input=>{const key=new URL(input);if(key.pathname===base.pathname+'index.html'||key.pathname===base.pathname+'reopen.htm')key.pathname=base.pathname;if(key.pathname.endsWith('/')||/\.html?$/.test(key.pathname))key.search='';return key.href;};
const publicFile=url=>url.origin===base.origin&&url.pathname.startsWith(base.pathname)&&(url.pathname===base.pathname||/\.(?:html?|js|css|woff2?|ttf|svg|png|jpe?g|webp|ico|pdf)$/.test(url.pathname));
function optional(promise,ms=500){let timer;return Promise.race([Promise.resolve(promise).catch(()=>null),new Promise(resolve=>{timer=setTimeout(()=>resolve(null),ms);})]).finally(()=>clearTimeout(timer));}
async function openCache(){try{return await optional(caches.open(CACHE));}catch{return null;}}
async function saved(key){const cache=await openCache();if(!cache)return null;try{return await optional(cache.match(key,{ignoreVary:true}));}catch{return null;}}
async function store(key,response){const cache=await openCache();if(!cache)return;try{await optional(cache.put(key,response),2000);}catch{}}
async function completeFetch(request){
 const controller=new AbortController(),timer=setTimeout(()=>controller.abort(),15000);
 try{
  const response=await fetch(request,{cache:'no-store',signal:controller.signal});
  if(!response.ok)return response;
  // Wait for the complete public file, not just HTTP headers, before replacing the known-good copy.
  const bytes=await response.arrayBuffer(),headers=new Headers(response.headers);
  headers.delete('content-encoding');headers.delete('content-length');
  return new Response(bytes,{status:response.status,statusText:response.statusText,headers});
 }finally{clearTimeout(timer);}
}
const unavailable=()=>new Response('<!doctype html><meta charset="utf-8"><title>Нет связи</title><p>Не удалось загрузить страницу. Проверьте соединение и повторите.</p><button onclick="location.reload()">Повторить</button>',{status:503,headers:{'Content-Type':'text/html; charset=utf-8'}});
self.addEventListener('install',event=>event.waitUntil((async()=>{try{const response=await completeFetch(rootKey);if(response.ok&&(await response.clone().text()).includes('data-cloudshop-embedded'))await store(rootKey,response);}catch{}await self.skipWaiting();})()));
self.addEventListener('activate',event=>event.waitUntil(self.clients.claim()));
self.addEventListener('fetch',event=>{
 const request=event.request,url=new URL(request.url);if(request.method!=='GET'||!publicFile(url))return;
 const key=keyFor(url),network=completeFetch(request);
 const update=network.then(response=>response.ok?store(key,response.clone()):null).catch(()=>{});
 // Register the lifetime promise synchronously: WebKit can reject a delayed waitUntil call.
 event.waitUntil(Promise.allSettled([network,update]));
 event.respondWith((async()=>{
  const cached=await saved(key);
  if(cached){const fresh=await optional(network,2500);return fresh?.ok?fresh:cached;}
  try{return await network;}catch{return unavailable();}
 })());
});
