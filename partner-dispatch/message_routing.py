"""Persist document and album routing independently from the currently displayed menu."""
import json,time,uuid
from pathlib import Path
from core import UserError
class MessageRouting:
 def __init__(self,q):
  self.q=q
  with q.lock,q.db:
   q.db.execute('create table if not exists upload_routes(chat integer,message integer,uid integer,direction text,primary key(chat,message))')
   q.db.execute('create table if not exists upload_groups(chat integer,group_id text,uid integer,direction text,primary key(chat,group_id))')
   q.db.execute('create table if not exists upload_choices(chat integer,message integer,uid integer,direction text,primary key(chat,message))')
   q.db.execute('create table if not exists upload_choice_times(chat integer,message integer,chosen_at real,primary key(chat,message))')
   q.db.execute('create table if not exists upload_pending(token text primary key,chat integer,group_key text,uid integer,messages text,direction text,unique(chat,group_key))')
   if 'finished' not in {r[1] for r in q.db.execute('pragma table_info(upload_pending)')}:q.db.execute('alter table upload_pending add column finished integer not null default 0')
 def choose(self,uid,direction,event=None):
  with self.q.lock,self.q.db:
   self.q.set_setting('direction:'+str(uid),direction or '')
   if event is not None and getattr(event,'id',None) is not None:
    self.q.db.execute('insert or replace into upload_choices values(?,?,?,?)',(event.chat_id,event.id,uid,direction))
    self.q.db.execute('insert or replace into upload_choice_times values(?,?,?)',(event.chat_id,event.id,time.time()))
   else:
    # Callback buttons may refer to a much older preview message. Their message ID
    # must not be used as the timestamp of this new explicit choice.
    self.q.db.execute('delete from upload_choices where uid=?',(uid,))
 def resolve(self,event,current):
  chat=event.chat_id;mid=event.id;uid=event.sender_id
  group=getattr(getattr(event,'message',None),'grouped_id',None)
  with self.q.lock,self.q.db:
   existing=self.q.db.execute('select direction from upload_routes where chat=? and message=? and uid=?',(chat,mid,uid)).fetchone()
   if existing:return existing[0]
   grouped=self.q.db.execute('select direction from upload_groups where chat=? and group_id=? and uid=?',(chat,str(group),uid)).fetchone() if group else None
   selected=self.q.db.execute('select direction from upload_choices where chat=? and uid=? and message<? order by message desc limit 1',(chat,uid,mid)).fetchone()
   direction=grouped[0] if grouped else selected[0] if selected else current
   group_key='group:'+str(group) if group else 'message:'+str(mid)
   pending=self.q.db.execute('select * from upload_pending where chat=? and group_key=?',(chat,group_key)).fetchone()
   choices=list(self.q.db.execute('select c.direction,t.chosen_at from upload_choices c join upload_choice_times t using(chat,message) where c.chat=? and c.uid=? and c.message<? order by c.message desc limit 2',(chat,uid,mid)))
   ambiguous=not grouped and len(choices)==2 and choices[0][0]=='dtf' and choices[1][0]=='wideformat' and choices[0][1]>time.time()-600 and direction=='dtf' and Path(getattr(getattr(event,'file',None),'name','') or '').suffix.lower() in ('.tif','.tiff')
   if pending or ambiguous:
    if not pending:
     token=uuid.uuid4().hex;self.q.db.execute('insert into upload_pending(token,chat,group_key,uid,messages,direction) values(?,?,?,?,?,null)',(token,chat,group_key,uid,json.dumps([mid])));event._new_route_prompt=True
     pending=self.q.db.execute('select * from upload_pending where token=?',(token,)).fetchone()
    ids=json.loads(pending['messages'])
    if mid not in ids:ids.append(mid);self.q.db.execute('update upload_pending set messages=? where token=?',(json.dumps(ids),pending['token']))
    if pending['direction'] is None:event._route_prompt=pending['token']
    else:direction=pending['direction']
   self.q.db.execute('insert or ignore into upload_routes values(?,?,?,?)',(chat,mid,uid,direction))
   if group:self.q.db.execute('insert or ignore into upload_groups values(?,?,?,?)',(chat,str(group),uid,direction))
   return direction

 async def prompt(self,w,event):
  from telethon import Button
  if getattr(event,'_new_route_prompt',False):
   base='route:'+event._route_prompt+':'
   await w.reply(event,'Набор TIFF пришёл после переключения с широкоформатной печати на ДТФ. Чтобы не отправить его не тому партнёру, выберите раздел для всего набора. Файлы пока не добавлены в очередь.',[[Button.inline('Широкоформатная печать',(base+'wideformat').encode())],[Button.inline('ДТФ-печать',(base+'dtf').encode())]])
 async def callback(self,w,event):
  _,token,direction=event.data.decode().split(':')
  if direction not in ('wideformat','dtf'):raise UserError('Неизвестный раздел.')
  with self.q.lock,self.q.db:
   row=self.q.db.execute('select * from upload_pending where token=?',(token,)).fetchone()
   if not row or row['uid']!=event.sender_id or row['chat']!=event.chat_id:raise UserError('Это загрузка другого сотрудника.')
   if row['direction'] and row['direction']!=direction:raise UserError('Для этого набора уже выбран другой раздел.')
   self.q.db.execute('update upload_pending set direction=? where token=?',(direction,token))
   ids=json.loads(row['messages'])
   for mid in ids:self.q.db.execute('update upload_routes set direction=? where chat=? and message=?',(direction,row['chat'],mid))
   if row['group_key'].startswith('group:'):self.q.db.execute('update upload_groups set direction=? where chat=? and group_id=?',(direction,row['chat'],row['group_key'].split(':',1)[1]))
  await event.answer('Раздел сохранён.')
  messages=await w.client.get_messages(row['chat'],ids=ids)
  if len([m for m in messages if m and m.document])!=len(ids):raise UserError('Не все исходные сообщения доступны в Telegram. Очередь не пополнена. Проверьте, не удалены ли файлы из чата, и повторите выбор.')
  from types import SimpleNamespace
  async def respond(text,**kwargs):return await w.client.send_message(row['chat'],text,**kwargs)
  for message in sorted((m for m in messages if m),key=lambda m:m.id):
   if not message.document:continue
   proxy=SimpleNamespace(is_private=True,sender_id=row['uid'],chat_id=row['chat'],id=message.id,raw_text='',document=message.document,photo=False,file=message.file,date=message.date,message=message,respond=respond,_dispatch_direction=direction)
   await w._on_message(proxy)
  with self.q.lock,self.q.db:self.q.db.execute('update upload_pending set finished=1 where token=?',(token,))
  await event.edit('Раздел для набора сохранён. Проверяйте подтверждение «Сохранён» для каждого файла.',buttons=None)

 async def show_pending(self,w,event):
  from telethon import Button
  with self.q.lock:rows=list(self.q.db.execute('select token from upload_pending where uid=? and chat=? and finished=0 limit 10',(event.sender_id,event.chat_id)))
  for row in rows:
   base='route:'+row['token']+':'
   await w.reply(event,'Есть набор файлов, для которого ещё не завершён выбор раздела. Выберите раздел или повторите ранее выбранный после восстановления связи.',[[Button.inline('Широкоформатная печать',(base+'wideformat').encode())],[Button.inline('ДТФ-печать',(base+'dtf').encode())]])
