import {createClient} from 'npm:@supabase/supabase-js@2.119.0';
const db=createClient(Deno.env.get('SUPABASE_URL')!,Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,{auth:{persistSession:false,autoRefreshToken:false}});
const ORIGINS=new Set(['https://polaroid-memories.looseporpoise4.chatgpt.site','https://polaroidstav76-cloud.github.io']);
const API='https://cloud-api.yandex.net/v1/disk';
class Problem extends Error{constructor(message:string,public status=400){super(message)}}
async function rpc(action:string,data:Record<string,unknown>={},actor:string|null=null):Promise<any>{const r=await db.rpc('memories_api',{p_action:action,p_data:data,p_actor:actor});if(r.error)throw new Problem(r.error.code?.startsWith('PT')||r.error.code==='P0001'?r.error.message:'Не удалось сохранить изменения. Проверьте поля и повторите.',/^PT[1-5][0-9]{2}$/.test(r.error.code||'')?Number(r.error.code.slice(2)):400);return r.data;}
async function disk(token:string,route:string,params:Record<string,string>={},method='GET'):Promise<any>{let r:Response;try{r=await fetch(API+route+'?'+new URLSearchParams(params),{method,headers:{Authorization:'OAuth '+token},signal:AbortSignal.timeout(25000)});}catch{throw new Problem('Яндекс Диск не отвечает. Повторите действие.',503)}if(route==='/resources'&&method==='PUT'&&r.status===409)return{};if(!r.ok){await r.body?.cancel();throw new Problem(r.status===401?'Доступ к Диску истёк. Обновите подключение в настройках.':r.status===507?'На Яндекс Диске закончилось место.':r.status===404?'Файл не найден на Диске.':'Не удалось выполнить операцию на Яндекс Диске.',r.status===404?404:502);}if(r.status===204)return{};return r.json();}
function trusted(value:unknown){try{const u=new URL(String(value));if(u.protocol==='https:'&&['yandex.net','yandex.ru','yandex.com','yadi.sk'].some(d=>u.hostname===d||u.hostname.endsWith('.'+d)))return u.href;}catch{}throw new Problem('Диск не выдал ссылку на файл. Повторите позже.',502);}
async function folders(token:string,path:string){const parts=path.slice(6).split('/');let p='disk:';for(const part of parts){if(!part)continue;p+='/'+part;await disk(token,'/resources',{path:p},'PUT');}}
async function secret(){const s=await rpc('disk_internal');if(!s?.token)throw new Problem('Хранилище ещё не подключено. Администратор может подключить его в настройках.',503);return s;}
function filename(value:unknown){return String(value||'').normalize('NFC').replace(/[\x00-\x1f\x7f/\\]/g,'_').trim().slice(0,180);}
function media(name:string,mime:string){const ext=name.split('.').pop()?.toLowerCase()||'';const groups:Record<string,string[]>={image:['jpg','jpeg','png','webp','gif','heic','heif','avif','tif','tiff','bmp'],video:['mp4','mov','webm','m4v','mkv','avi','mpeg','mpg'],audio:['mp3','m4a','wav','ogg','oga','flac','aac','opus']};for(const[k,v]of Object.entries(groups))if(v.includes(ext))return k;throw new Problem('Поддерживаются фото, видео и музыка. Этот формат не подходит.');}
export async function handle(req:Request):Promise<Response>{
 const origin=req.headers.get('origin')||'',headers:Record<string,string>={'Content-Type':'application/json; charset=utf-8','Cache-Control':'no-store','Vary':'Origin','Access-Control-Allow-Headers':'authorization, apikey, content-type','Access-Control-Allow-Methods':'POST, OPTIONS','X-Content-Type-Options':'nosniff'};
 if(ORIGINS.has(origin))headers['Access-Control-Allow-Origin']=origin;
 const reply=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers});
 if(origin&&!ORIGINS.has(origin))return reply({error:'Недопустимый источник запроса'},403);
 if(req.method==='OPTIONS')return new Response(null,{status:204,headers});if(req.method!=='POST')return reply({error:'Используйте POST'},405);
 try{
  if(Number(req.headers.get('content-length')||0)>20000)throw new Problem('Слишком большой запрос',413);const raw=await req.text();if(raw.length>20000)throw new Problem('Слишком большой запрос',413);let body;try{body=JSON.parse(raw)}catch{throw new Problem('Некорректный запрос');}
  const action=String(body.action||''),data=body.data&&typeof body.data==='object'&&!Array.isArray(body.data)?body.data:{};
  const publicActions=['manifest','file'];const adminActions=['status','configure','list','create','album','update','reserve','retry','complete','remove','reorder'];if(![...publicActions,...adminActions].includes(action))throw new Problem('Неизвестное действие');
  let actor:string|null=null;
  if(adminActions.includes(action)){
   const jwt=(req.headers.get('authorization')||'').replace(/^Bearer\s+/i,'');if(!jwt)throw new Problem('Войдите под логином администратора',401);
   const user=await db.auth.getUser(jwt);if(user.error||!user.data.user)throw new Problem('Войдите повторно',401);actor=user.data.user.id;
   // Verify role before calling Disk or exposing any settings.
   await rpc('list',{},actor);
  }
  if(action==='manifest')return reply(await rpc('manifest',data));
  if(action==='file'){
   const file=await rpc('file',data),s=await secret();const result=await disk(s.token,'/resources/download',{path:file.path});return reply({href:trusted(result.href),name:file.name,size:file.size,kind:file.kind});
  }
  if(action==='configure'||action==='status'){
   let s=await rpc('disk_internal');
   if(action==='configure'||!s?.token){
    let token=String(data.token||'').trim();if(action==='status'){const fallback=await db.rpc('photo_links_api',{p_action:'secret',p_data:{},p_actor:null});token=fallback.data?.token||'';}
    if(!token)return reply({configured:false});if(token.length<20||token.length>1000)throw new Problem('Вставьте OAuth-токен Яндекс Диска');
    const info=await disk(token,'/');if(!info.user?.uid)throw new Problem('Не удалось определить аккаунт Диска',502);
    await rpc('disk_configure',{token,account_id:String(info.user.uid),account_name:info.user.display_name||info.user.login||'Яндекс Диск'},actor);await folders(token,'disk:/Polaroid-Memories');s={token,account_id:String(info.user.uid),account_name:info.user.display_name||info.user.login};
   }
   const info=await disk(s.token,'/');return reply({configured:true,account_name:s.account_name,free:Number(info.total_space)-Number(info.used_space),total:info.total_space});
  }
  if(['list','album','update','reorder'].includes(action))return reply(await rpc(action,data,actor));
  if(action==='create'){const s=await secret();const album=await rpc('create',data,actor);try{await folders(s.token,'disk:/Polaroid-Memories/'+album.id);}catch{/* A later upload retries folder creation; the album record remains available. */}return reply(album);}
  if(action==='reserve'||action==='retry'){
   let file;const s=await secret();if(action==='reserve'){const name=filename(data.name),kind=media(name,String(data.mime||''));if(!Number.isSafeInteger(Number(data.size))||Number(data.size)<1||Number(data.size)>2147483648)throw new Problem('Размер файла — до 2 ГБ');file=await rpc('reserve',{...data,name,kind,mime:String(data.mime||'application/octet-stream')},actor);}else file=await rpc('upload_file',data,actor);await folders(s.token,file.path.slice(0,file.path.lastIndexOf('/')));const slot=await disk(s.token,'/resources/upload',{path:file.path,overwrite:'true'});return reply({file_id:file.id,href:trusted(slot.href),name:file.name});
  }
  if(action==='complete'){
   const file=await rpc('upload_file',data,actor),s=await secret();const info=await disk(s.token,'/resources',{path:file.path,fields:'size,type'});
   if(info.type!=='file'||Number(info.size)!==Number(file.size))throw new Problem('Файл загрузился не полностью. Повторите загрузку.');await rpc('complete',data,actor);return reply({ok:true});
  }
  if(action==='remove'){
   // First revoke the page's access. Keep the original on Disk for recovery.
   await rpc('remove',data,actor);return reply({ok:true});
  }
  throw new Problem('Неизвестное действие');
 }catch(e){if(e instanceof Problem)return reply({error:e.message},e.status);return reply({error:'Не удалось выполнить действие. Повторите чуть позже.'},500);}
}
Deno.serve(handle);

