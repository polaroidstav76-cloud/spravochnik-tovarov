import asyncio,tempfile,time,unittest,hashlib
from types import SimpleNamespace
from datetime import datetime
from unittest.mock import AsyncMock,patch
from core import Queue,UserError,MOSCOW
from worker import Worker
from schedule_slots import parse_times
import mail_templates
class Dispatch15(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory();self.q=Queue(self.tmp.name);self.q.join(1,'A');self.q.join(2,'B');self.q.set_setting('owner',1);self.w=Worker(self.q,{'sender':'s@example.invalid','recipient':'r@example.invalid','disk_token':'fake','masterphoto_recipient':'c@example.invalid'},lambda _:None);self.w.client=SimpleNamespace(send_message=AsyncMock())
 def tearDown(self):self.q.db.close();self.tmp.cleanup()
 def event(self,uid=1):return SimpleNamespace(sender_id=uid,chat_id=uid,respond=AsyncMock(),document=False)
 def doc(self,i):return SimpleNamespace(id=i,document=True,file=SimpleNamespace(name=f'{i}.jpg',size=100),date=datetime.now(MOSCOW),message=object())
 def test_album_limits_reject_entire_set_and_one_plus_one(self):
  m=self.w.masterphoto;e=self.event();asyncio.run(m.handle(e,'Односторонние визитки'))
  with self.assertRaises(UserError):asyncio.run(m.accept_documents(e,[self.doc(1),self.doc(2)]))
  self.assertEqual(self.q.waiting('masterphoto'),[])
  asyncio.run(m.accept_documents(e,[self.doc(1)]))
  with self.assertRaises(UserError):asyncio.run(m.accept_documents(e,[self.doc(2)]))
  self.assertEqual(len(self.q.waiting('masterphoto')),1)
  asyncio.run(m.handle(self.event(2),'Двусторонние визитки'))
  with self.assertRaises(UserError):asyncio.run(m.accept_documents(self.event(2),[self.doc(3),self.doc(4),self.doc(5)]))
  asyncio.run(m.accept_documents(self.event(2),[self.doc(3),self.doc(4)]));self.assertEqual(len(m.files(m.current(2)['id'])),2)
 def test_owner_templates_distinct_literal_and_link_preserved(self):
  e=self.event();self.q.set_setting('email_edit:1','dtf');asyncio.run(mail_templates.handle(self.w,e,'Мой текст {link} {unknown}'));self.assertEqual(mail_templates.template(self.q,'dtf'),'Мой текст {link} {unknown}');self.assertNotEqual(mail_templates.template(self.q,'wideformat'),mail_templates.template(self.q,'dtf'))
  self.assertIn('https://example.invalid',mail_templates.body({'email_template:dtf':'Текст без ссылки'},'dtf',{'link':'https://example.invalid'}))
  self.assertFalse(asyncio.run(mail_templates.handle(self.w,self.event(2),'Тексты писем')))
 def test_multiple_cutoffs_and_empty_schedule_publication(self):
  self.q.set_setting('dispatch_times','12:00,15:00,18:00');self.q.set_setting('automatic','1')
  noon=datetime(2026,11,28,12,1,tzinfo=MOSCOW);r=self.q.add(1,1,1,'a.tif',1,noon.timestamp())
  self.assertIsNone(self.q.claim('r@example.invalid',noon.timestamp()))
  afternoon=noon.replace(hour=15,minute=0);self.assertIsNotNone(self.q.claim('r@example.invalid',afternoon.timestamp()))
  self.assertEqual(self.w.features.next_slot('wideformat',noon).hour,15)
  self.assertGreater(len(self.w.vpn.slots(noon)),8)
  with self.assertRaises(ValueError):parse_times('25:00')
 def test_retry_ten_actual_failures_paused_and_owner_notice_once(self):
  t=datetime(2026,11,28,19,tzinfo=MOSCOW).timestamp();r=self.q.add(1,1,1,'a.tif',1,t-1);p=self.q.path(r);p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes(b'x');self.q.downloaded(r['id'],hashlib.sha256(b'x').hexdigest());bid=self.q.claim('r@example.invalid',t,manual=True)
  with patch('worker.Disk') as disk:
   disk.return_value.upload.side_effect=UserError('Нет интернета')
   for i in range(10):
    with patch('retry_policy.time.time',return_value=t+i*60):asyncio.run(self.w.process_batch(self.q.batch(bid)))
   self.assertEqual(self.w.retries.count(bid),10);self.assertEqual(disk.return_value.upload.call_count,10)
   with patch('retry_policy.time.time',return_value=t+900):asyncio.run(self.w.process_batch(self.q.batch(bid)))
   self.assertEqual(disk.return_value.upload.call_count,10)
  asyncio.run(self.w.monitor.notify(self.w.client));asyncio.run(self.w.monitor.notify(self.w.client));self.w.client.send_message.assert_awaited();self.assertEqual(self.q.setting('send_paused:'+bid),'1');self.w.retries.resume(bid);self.assertEqual(self.w.retries.count(bid),0)
