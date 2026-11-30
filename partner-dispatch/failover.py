"""Fenced active/standby operation with a shared durable inbox and metadata journal.
Originals are fetched from Telegram on the standby; secrets remain in Windows DPAPI.
"""
import asyncio,hashlib,json,re,time,urllib.request,urllib.error,sqlite3
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from core import UserError,safe_name,DIRECTIONS
ENDPOINT='https://tmxluzvymwldtxbaiekn.supabase.co/functions/v1/print-runtime'
SHARED=('owner_code','join_code','responsible_code','recipient','dtf_recipient','workshop_recipient','masterphoto_recipient','sender')
class LeaseLost(UserError):pass
class RuntimeClient:
 def __init__(self,token=''):self.token=token
 def request(self,action,payload=None):
  raw=json.dumps({'action':action,'payload':payload or {}},ensure_ascii=False).encode()
  request=urllib.request.Request(ENDPOINT,data=raw,headers={'Content-Type':'application/json','X-Device-Token':self.token},method='POST')
  try:
   with urllib.request.urlopen(request,timeout=12) as response:return json.load(response)['result']
  except urllib.error.HTTPError as error:
   try:message=json.loads(error.read()).get('error','Не удалось синхронизировать очередь.')
   except Exception:message='Не удалось синхронизировать очередь.'
   raise LeaseLost(message) from None
  except (OSError,ValueError,KeyError):raise ConnectionError('Нет связи с общим журналом бота. Этот компьютер приостановил отправку.') from None
class GuardedMessage:
 def __init__(self,runtime,message):self.runtime=runtime;self.message=message
 def __getattr__(self,key):return getattr(self.message,key)
 async def edit(self,*args,**kwargs):self.runtime.check();return await self.message.edit(*args,**kwargs)
class GuardedClient:
 def __init__(self,runtime,client):self.runtime=runtime;self.client=client
 def __getattr__(self,key):return getattr(self.client,key)
 async def send_message(self,*args,**kwargs):self.runtime.check();return GuardedMessage(self.runtime,await self.client.send_message(*args,**kwargs))
 async def send_file(self,*args,**kwargs):self.runtime.check();return await self.client.send_file(*args,**kwargs)
 async def edit_message(self,*args,**kwargs):self.runtime.check();return await self.client.edit_message(*args,**kwargs)
class Failover:
 def __init__(self,w):
  self.w=w;self.q=w.q;self.api=RuntimeClient(w.c['runtime_token']);self.epoch=None;self.revision=0;self.deadline=0.;self.adopted=False;self.processing=False;self.processing_event=None;self.lock=asyncio.Lock();self.claims={};self.raw_client=None;self.last_status=''
  self.q.accept_event('runtime_schema','bootstrap')
  with self.q.lock,self.q.db:self.q.db.execute('create table if not exists schedule_notices(user integer,direction text,due text,primary key(user,direction,due))')
 @property
 def active(self):return self.adopted and time.monotonic()<self.deadline
 def check(self):
  if not self.active:raise LeaseLost('Компьютер сейчас в резерве или нет подтверждения общего журнала. Отправка приостановлена.')
 def tables(self):
  with self.q.lock:return [r[0] for r in self.q.db.execute("select name from sqlite_master where type='table' and name not like 'sqlite_%'") if re.fullmatch('[a-z_]+',r[0])]
 def snapshot(self,done=None):
  with self.q.lock:
   tables={name:[dict(r) for r in self.q.db.execute('select * from '+name)] for name in self.tables()}
   tables['settings']=[r for r in tables['settings'] if not r['key'].startswith('cluster_local:') and r['key']!='background_autostart']
   if self.processing_event and self.processing_event!=done:
    kind,key=self.processing_event.split(':',1);tables['processed_updates']=[r for r in tables.get('processed_updates',[]) if (r['kind'],r['key'])!=(kind,key)]
  result={'tables':tables,'config':{k:self.w.c.get(k,'') for k in SHARED}}
  if len(json.dumps(result,ensure_ascii=False).encode())>2100000:raise UserError('Общий журнал достиг 2 МБ. Отправка остановлена: требуется сопровождение и архивирование истории.')
  return result
 def adopt(self,state,jobs):
  if state:
   local=set(self.tables());tables=state.get('tables',{})
   if not set(tables)<=local:raise UserError('Версии двух программ различаются. Установите одинаковую новую версию на обоих ПК.')
   for row in tables.get('files',[]):
    if safe_name(row['name'])!=row['name'] or row['direction'] not in DIRECTIONS:raise UserError('Повреждены имена файлов в общем журнале.')
   for row in tables.get('batches',[]):
    if not re.fullmatch('[a-f0-9]{32}',row['id']):raise UserError('Повреждён номер заказа в журнале.')
   for row in tables.get('dtf_reviews',[]):
    if safe_name(row['path'])!=row['path']:raise UserError('Повреждён путь холста в журнале.')
   with self.q.lock:
    self.q.db.commit();self.q.db.execute('pragma foreign_keys=OFF')
    try:
     self.q.db.execute('begin')
     local_settings=[dict(r) for r in self.q.db.execute("select * from settings where key like 'cluster_local:%' or key='background_autostart'")]
     for name in tables:self.q.db.execute('delete from '+name)
     for name,rows in tables.items():
      columns={r[1] for r in self.q.db.execute('pragma table_info('+name+')')}
      for row in rows:
       if not set(row)<=columns:raise UserError('Несовместимая структура журнала. Обновите оба компьютера.')
       keys=list(row);self.q.db.execute('insert into '+name+'('+','.join('"'+k+'"' for k in keys)+') values('+','.join('?' for _ in keys)+')',[row[k] for k in keys])
     for r in local_settings:self.q.db.execute('insert or replace into settings values(?,?)',(r['key'],r['value']))
     self.q.db.commit()
    except Exception:self.q.db.rollback();raise
    finally:self.q.db.execute('pragma foreign_keys=ON')
   self.w.c.update({k:v for k,v in state.get('config',{}).items() if k in SHARED})
   pending=json.loads(self.q.setting('cluster_local:pending_config','{}'))
   self.w.c.update({k:v for k,v in pending.get('config',{}).items() if k in SHARED})
   for key,value in pending.get('settings',{}).items():self.q.set_setting(key,value)
   self.q.set_setting('cluster_local:shared',json.dumps({k:self.w.c.get(k,'') for k in SHARED}))
  with self.q.lock,self.q.db:
   self.q.db.execute("update batches set state='collecting' where state in ('packing','uploading','ready')")
   self.q.db.execute("update batches set state='uncertain',notified=0,error='Основной компьютер отключился во время передачи письма. Проверьте ящик перед повтором.' where state='submitting'")
   self.q.db.execute("update files set state='queued',next_try=0 where state='downloading'")
   self.q.db.execute('update dtf_reviews set uploading=0')
  # Only metadata is replicated. Missing originals are fetched by the normal downloader.
  for row in self.q.db.execute("select * from files where state='ready'").fetchall():
   path=self.q.path(row)
   if not path.is_file() or path.stat().st_size!=row['size']:
    with self.q.lock,self.q.db:self.q.db.execute("update files set state='queued',attempts=0,next_try=0 where id=?",(row['id'],))
  self.apply_jobs(jobs,takeover=True)
 def apply_jobs(self,jobs,takeover=False):
  with self.q.lock,self.q.db:
   for job in jobs:
    state='sent' if job['status']=='sent' else 'uncertain' if takeover and job['status'] in ('submitting','uncertain') else None
    if state:self.q.db.execute('update batches set state=?,notified=0 where id=? and state not in (\'sent\',\'cancelled\')',(state,job['batch']))
 def idle(self):
  if self.processing:return False
  with self.q.lock:return not self.q.db.execute("select 1 from files where state='downloading' union all select 1 from batches where state in ('packing','uploading','ready','submitting','review','editing') limit 1").fetchone()
 async def call(self,action,payload=None):return await asyncio.to_thread(self.api.request,action,payload)
 async def flush(self,done=None):
  async with self.lock:
   self.check();result=await self.call('checkpoint',{'epoch':self.epoch,'revision':self.revision,'snapshot':self.snapshot(done),'done':done});self.revision=result['revision']
   self.q.set_setting('cluster_local:pending_config','{}')
 async def pulse(self):
  async with self.lock:
   started=time.monotonic();result=await self.call('pulse',{'bot_id':int(self.w.c['bot_token'].split(':')[0]),'protocol':'1','idle':self.idle(),'want_state':not self.active})
   if result['active']:
    fresh=not self.adopted or self.epoch!=result['epoch'] or started>=self.deadline
    self.deadline=started+result['ttl']-5;self.epoch=result['epoch'];self.revision=result['revision']
    if fresh:
     self.adopted=False
     await asyncio.to_thread(self.adopt,result.get('snapshot'),result.get('jobs',[]));self.adopted=True
     self.w.cached.clear();self.w.cards.cards.clear();self.w.cards.last.clear()
    else:self.apply_jobs(result.get('jobs',[]))
   else:self.deadline=0;self.adopted=False
   status=('Основной' if result['role']=='primary' else 'Запасной')+(' · активен' if self.active else ' · ожидает, работает другой компьютер')
   if status!=self.last_status:self.w.log(status);self.last_status=status
   self.q.set_setting('cluster_local:status',status)
 async def heartbeat(self):
  while self.w.running:
   try:
    if self.active:await self.flush() # Persist all changes before an idle handover.
    await self.pulse()
    if self.active:await self.flush()
   except asyncio.CancelledError:raise
   except Exception as error:
    self.deadline=0;self.adopted=False
    status=str(error) if isinstance(error,UserError) else 'Нет связи с общим журналом. Отправка остановлена.'
    if status!=self.last_status:self.w.log(status);self.last_status=status
    self.q.set_setting('cluster_local:status',status)
   await asyncio.sleep(5)
 async def ingest(self,kind,event):
  if not event.is_private:return
  payload={'kind':kind,'uid':event.sender_id,'chat':event.chat_id}
  if kind=='message':payload.update(id=event.id,text=event.raw_text or '',document=bool(event.document),photo=bool(getattr(event,'photo',False)));key='message:'+str(event.chat_id)+':'+str(event.id)
  elif kind=='album':payload.update(ids=[m.id for m in event.messages],group=str(event.grouped_id));key='album:'+str(event.chat_id)+':'+str(event.grouped_id)
  else:
   query=event.query;mid=getattr(event,'message_id',None) or getattr(query,'msg_id',None)
   payload.update(id=mid,data=event.data.hex(),query=str(query.query_id));key='callback:'+str(query.query_id)
  # Capture updates on both peers. A failed primary cannot lose the only copy of an event.
  while self.w.running:
   try:await self.call('enqueue',{'key':key,'event':payload});return
   except asyncio.CancelledError:raise
   except Exception:await asyncio.sleep(3)
 async def event(self,data):
  from telethon import functions
  chat=data['chat'];uid=data['uid'];kind=data['kind']
  async def respond(text,**kwargs):return await self.w.client.send_message(chat,text,**kwargs)
  if kind=='album':
   messages=await self.raw_client.get_messages(chat,ids=data['ids']);return SimpleNamespace(is_private=True,sender_id=uid,chat_id=chat,grouped_id=int(data['group']),messages=[m for m in messages if m],respond=respond)
  if kind=='callback':
   async def answer(text='',alert=False):
    self.check()
    try:return await self.raw_client(functions.messages.SetBotCallbackAnswerRequest(query_id=int(data['query']),message=text or '',alert=alert))
    except Exception:return None # The queue action remains valid even when Telegram's toast expired.
   async def edit(text,**kwargs):return await self.w.client.edit_message(chat,data['id'],text,**kwargs)
   return SimpleNamespace(is_private=True,sender_id=uid,chat_id=chat,data=bytes.fromhex(data['data']),query=SimpleNamespace(query_id=int(data['query'])),message_id=data['id'],respond=respond,answer=answer,edit=edit)
  if data['document']:
   message=await self.raw_client.get_messages(chat,ids=data['id'])
   if not message or not message.document:raise UserError('Исходное сообщение недоступно в Telegram. Попросите сотрудника отправить файл заново.')
   return SimpleNamespace(is_private=True,sender_id=uid,chat_id=chat,id=data['id'],raw_text=data['text'],document=message.document,photo=False,file=message.file,date=message.date,message=message,respond=respond)
  return SimpleNamespace(is_private=True,sender_id=uid,chat_id=chat,id=data['id'],raw_text=data['text'],document=False,photo=data.get('photo',False),respond=respond)
 async def drain(self):
  while self.w.running:
   if not self.active:await asyncio.sleep(1);continue
   try:
    self.check();item=await self.call('next',{'epoch':self.epoch})
    if not item:await asyncio.sleep(1);continue
    self.processing=True;self.processing_event=item['key']
    try:
     event=await self.event(item['event']);await getattr(self.w,'process_'+item['event']['kind'])(event)
    except UserError as error:
     await self.w.client.send_message(item['event']['chat'],str(error),parse_mode=None)
    await self.flush(done=item['key'])
   except asyncio.CancelledError:raise
   except Exception:await asyncio.sleep(3)
   finally:self.processing=False;self.processing_event=None
 async def claim_mail(self,bid):
  async with self.lock:
   self.check();result=await self.call('mail_claim',{'epoch':self.epoch,'revision':self.revision,'snapshot':self.snapshot(),'batch':bid});self.revision=result['revision'];self.claims[bid]=result['nonce']
 async def mail_result(self,bid,status):
  await self.call('mail_result',{'batch':bid,'nonce':self.claims[bid],'status':status})
 async def resolve_mail(self,bid,received):
  self.check();await self.call('resolve_mail',{'epoch':self.epoch,'batch':bid,'received':received});self.q.reset_uncertain(bid,received);await self.flush()
 async def ensure_artifact(self,b):
  if b['direction']!='dtf':return True
  review=self.w.dtf_review.get(b['id'])
  if not review:return True
  path=self.q.root/'archives'/b['id']/review['path']
  if path.is_file():return True
  if self.w.transfer_cache.get(b['id']):return True
  path.parent.mkdir(parents=True,exist_ok=True)
  if review['replacement']:
   row=self.q.db.execute('select chat,message from dtf_replacement_messages where batch=? and accepted=1 order by message desc limit 1',(b['id'],)).fetchone()
   if not row:raise UserError('Не найдено сообщение с исправленным холстом. Отправьте готовый PNG повторно.')
   message=await self.raw_client.get_messages(row['chat'],ids=row['message']);temp=path.with_suffix('.restore.part');await self.raw_client.download_media(message,file=str(temp))
   from dtf_review import validate_ready,make_preview
   _,_,digest=await asyncio.to_thread(validate_ready,temp)
   if digest!=review['sha']:raise UserError('Восстановленный холст не совпадает с принятым. Отправка остановлена.')
   temp.replace(path);await asyncio.to_thread(make_preview,path,path.with_suffix('.preview.png'));return True
  if any(r['state']!='ready' for r in self.q.batch_files(b['id'])):return False
  from dtf_render import build_sheet
  state=b['state']
  if not self.q.transition(b['id'],state,'packing'):return False
  try:
   restored=await asyncio.to_thread(build_sheet,self.q,b['id'])
   with restored.open('rb') as f:digest=hashlib.file_digest(f,'sha256').hexdigest()
   if digest!=review['sha']:raise UserError('Раскладка после восстановления отличается. Нужна повторная проверка макета.')
  finally:self.q.transition(b['id'],'packing',state)
  return True
