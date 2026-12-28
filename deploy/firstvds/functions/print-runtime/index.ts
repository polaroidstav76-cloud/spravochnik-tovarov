import {createClient} from 'npm:@supabase/supabase-js@2.119.0';
const db=createClient(Deno.env.get('SUPABASE_URL')!,Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,{auth:{persistSession:false,autoRefreshToken:false}});
const actions=new Set(['create','join','code','enqueue','pulse','checkpoint','mail_claim','mail_result','next','release','resolve_mail']);
Deno.serve(async(req:Request)=>{
 const reply=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{'Content-Type':'application/json','Cache-Control':'no-store'}});
 if(req.method!=='POST')return reply({error:'Method not allowed'},405);
 try{
  if(Number(req.headers.get('content-length')||0)>2300000)return reply({error:'Слишком большой журнал очереди'},413);
  const raw=await req.text();if(raw.length>2300000)return reply({error:'Слишком большой журнал очереди'},413);
  const body=JSON.parse(raw);if(!actions.has(body.action))return reply({error:'Unknown action'},400);
  const token=req.headers.get('x-device-token')||'';
  if(body.action!=='join'&&!/^[a-f0-9]{64}$/.test(token))return reply({error:'Нет доступа компьютера'},401);
  const {data,error}=await db.rpc('print_runtime_api',{p_action:body.action,p_token:token,p_payload:body.payload||{}});
  if(error)return reply({error:['PT401','PT403','PT409'].includes(error.code)?error.message:'Не удалось синхронизировать очередь. Проверьте параметры и подключение.',code:error.code},error.code==='PT401'?401:error.code==='PT403'?403:error.code==='PT409'?409:400);
  return reply({result:data});
 }catch{return reply({error:'Некорректный запрос или нет связи с сервером'},400)}
});

