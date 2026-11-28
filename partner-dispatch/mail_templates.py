"""Owner-editable plain-text letters; only known placeholders are substituted."""
from core import DIRECTIONS,UserError
KEYS=('wideformat','dtf','workshop','masterphoto')
DEFAULT='Здравствуйте!\nОтправляем файлы на печать. Скачать можно по ссылке:\n\n{link}\n{composition}\nЭто сообщение отправлено автоматически. Если есть проблемы с файлом, пожалуйста, напишите нам.'
CARD='Здравствуйте! Распечатайте, пожалуйста, визитки ({sides}), количество {quantity} шт. Счёт на оплату отправьте на эту же почту. Спасибо. Это письмо отправлено автоматически. Если есть проблемы с файлом, пожалуйста, напишите нам.'
def template(q,direction):return q.setting('email_template:'+direction,CARD if direction=='masterphoto' else DEFAULT)
def body(config,direction,values):
 text=config.get('email_template:'+direction) or (CARD if direction=='masterphoto' else DEFAULT)
 for key,value in values.items():text=text.replace('{'+key+'}',str(value))
 if direction!='masterphoto' and values.get('link') and values['link'] not in text:text+='\n\nСсылка на файлы:\n'+values['link']
 return text
async def handle(w,event,text):
 uid=event.sender_id
 if str(uid)!=w.q.setting('owner'):return False
 if text in ('Тексты писем','/letters'):
  from telethon import Button
  w.q.set_setting('email_edit:'+str(uid),'')
  await w.reply(event,'Выберите партнёра. Текст можно менять отдельно для каждого направления.',[[Button.inline(DIRECTIONS[k]['label'],('letter:'+k).encode())] for k in KEYS]);return True
 direction=w.q.setting('email_edit:'+str(uid))
 if not direction:return False
 if text in ('Отмена','Главное меню','Назад','/start','/menu'):
  w.q.set_setting('email_edit:'+str(uid),'');return False
 if not text or getattr(event,'document',None):raise UserError('Сейчас редактируется письмо. Отправьте текст либо нажмите «Главное меню» для отмены.')
 if len(text)>3000:raise UserError('Текст письма должен быть не длиннее 3 000 символов.')
 w.q.set_setting('email_template:'+direction,text);w.q.set_setting('email_edit:'+str(uid),'')
 await w.reply(event,'Текст письма сохранён для «'+DIRECTIONS[direction]['label']+'».');return True
async def callback(w,event):
 if str(event.sender_id)!=w.q.setting('owner'):raise UserError('Тексты писем меняет только владелец.')
 direction=event.data.decode().split(':')[1]
 if direction not in KEYS:raise UserError('Неизвестный партнёр.')
 w.q.set_setting('email_edit:'+str(event.sender_id),direction)
 await event.answer();await w.reply(event,'Текущий текст «'+DIRECTIONS[direction]['label']+'»:\n\n'+template(w.q,direction)+'\n\nОтправьте новый текст одним сообщением. Подстановки: {link} — ссылка; {composition} — состав широкоформатной печати; {quantity} — тираж визиток; {sides} — односторонние/двусторонние. Если ссылку не указать, бот добавит её сам. Для отмены — «Главное меню».')
