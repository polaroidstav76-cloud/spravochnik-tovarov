import asyncio,tempfile,unittest
from datetime import datetime,timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock
from core import Queue
from worker import Worker
class UploadRouting(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory();self.q=Queue(self.tmp.name);self.q.join(1,'Branch');self.w=Worker(self.q,{},lambda _:None);self.w.reply=AsyncMock()
 def tearDown(self):self.q.db.close();self.tmp.cleanup()
 def choice(self,mid,name):
  return SimpleNamespace(is_private=True,sender_id=1,chat_id=1,id=mid,raw_text=name,document=False,photo=False)
 def doc(self,mid,name,group=None):
  return SimpleNamespace(is_private=True,sender_id=1,chat_id=1,id=mid,raw_text='',document=True,photo=False,file=SimpleNamespace(name=name,size=20),date=datetime.now(timezone.utc),message=SimpleNamespace(grouped_id=group))
 def test_three_wide_files_stay_wide_while_dtf_uploads_and_after_restart(self):
  asyncio.run(self.w.on_message(self.choice(10,'Широкоформатная печать')))
  names=['самоклейка интерьер 100х100.tif','фото 50х50.tif','холст 30х40.tif']
  asyncio.run(self.w.on_message(self.doc(11,names[0],99)))
  asyncio.run(self.w.on_message(self.choice(12,'ДТФ-печать')))
  asyncio.run(self.w.on_message(self.doc(13,names[1],99)))
  self.q.db.close();self.q=Queue(self.tmp.name);self.w=Worker(self.q,{},lambda _:None);self.w.reply=AsyncMock()
  asyncio.run(self.w.on_message(self.doc(14,names[2],99)))
  asyncio.run(self.w.on_message(self.doc(15,'новый принт.png',100)))
  self.assertEqual([r['name'] for r in self.q.waiting('wideformat')],names);self.assertEqual([r['name'] for r in self.q.waiting('dtf')],['новый принт.png'])
  for r in self.q.waiting('wideformat'):self.q.downloaded(r['id'],'fakehash')
  self.assertTrue(all(r['direction']=='wideformat' and r['state']=='ready' for r in self.q.waiting('wideformat')))
 def test_delayed_older_message_uses_menu_at_original_message_position(self):
  asyncio.run(self.w.on_message(self.choice(10,'Широкоформатная печать')))
  asyncio.run(self.w.on_message(self.choice(20,'ДТФ-печать')))
  asyncio.run(self.w.on_message(self.doc(15,'late.tif')))
  self.assertEqual(len(self.q.waiting('wideformat')),1);self.assertEqual(self.q.waiting('dtf'),[])
 def test_callback_choice_is_current_but_does_not_redirect_old_album(self):
  asyncio.run(self.w.on_message(self.choice(10,'Широкоформатная печать')))
  asyncio.run(self.w.on_message(self.doc(11,'a.tif',99)))
  self.w.choose(1,'dtf')
  asyncio.run(self.w.on_message(self.doc(12,'b.tif',99)));asyncio.run(self.w.on_message(self.doc(13,'c.png',100)))
  self.assertEqual(len(self.q.waiting('wideformat')),2);self.assertEqual(len(self.q.waiting('dtf')),1)
 def test_masterphoto_album_stays_masterphoto_after_menu_switch(self):
  asyncio.run(self.w.on_message(self.choice(10,'Мастерфото')))
  e=self.doc(11,'a.jpg',99);asyncio.run(self.w.on_message(e))
  asyncio.run(self.w.on_message(self.choice(12,'ДТФ-печать')))
  self.w.masterphoto.album=AsyncMock()
  album=SimpleNamespace(is_private=True,sender_id=1,chat_id=1,grouped_id=99,messages=[SimpleNamespace(id=11,grouped_id=99)])
  asyncio.run(self.w.on_album(album));self.w.masterphoto.album.assert_awaited_once()

 def test_entire_album_received_after_switch_is_held_then_routed_explicitly(self):
  asyncio.run(self.w.on_message(self.choice(10,'Широкоформатная печать')))
  asyncio.run(self.w.on_message(self.choice(12,'ДТФ-печать')))
  events=[self.doc(13+i,name,99) for i,name in enumerate(['самоклейка интерьер 100х100.tif','фото 50х50.tif','холст 30х40.tif'])]
  for event in events:asyncio.run(self.w.on_message(event))
  self.assertEqual(self.q.waiting('wideformat'),[]);self.assertEqual(self.q.waiting('dtf'),[])
  token=self.q.db.execute('select token from upload_pending').fetchone()[0]
  messages=[SimpleNamespace(id=e.id,document=True,file=e.file,date=e.date) for e in events]
  self.w.client=SimpleNamespace(get_messages=AsyncMock(return_value=messages),send_message=AsyncMock())
  callback=SimpleNamespace(sender_id=1,chat_id=1,data=f'route:{token}:wideformat'.encode(),answer=AsyncMock(),edit=AsyncMock())
  asyncio.run(self.w.routing.callback(self.w,callback));asyncio.run(self.w.routing.callback(self.w,callback))
  self.assertEqual(len(self.q.waiting('wideformat')),3);self.assertEqual(self.q.waiting('dtf'),[])
 def test_held_upload_reappears_on_menu_after_restart(self):
  asyncio.run(self.w.on_message(self.choice(10,'Широкоформатная печать')));asyncio.run(self.w.on_message(self.choice(12,'ДТФ-печать')))
  asyncio.run(self.w.on_message(self.doc(13,'held.tif',99)))
  self.q.db.close();self.q=Queue(self.tmp.name);self.w=Worker(self.q,{},lambda _:None);self.w.reply=AsyncMock()
  asyncio.run(self.w.on_message(self.choice(20,'/start')))
  self.assertTrue(any('Есть набор файлов' in call.args[1] for call in self.w.reply.await_args_list))
