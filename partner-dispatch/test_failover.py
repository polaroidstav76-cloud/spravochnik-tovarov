import asyncio,tempfile,time,unittest
from contextlib import ExitStack,nullcontext
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock,Mock
from worker import Worker
from failover import GuardedClient,LeaseLost
from services import UploadReader
class FailoverTests(unittest.TestCase):
 def setUp(self):self.resources=ExitStack()
 def tearDown(self):self.resources.close()
 def temp(self):return nullcontext(self.resources.enter_context(tempfile.TemporaryDirectory()))
 def worker(self,root):
  from core import Queue
  q=Queue(root);self.resources.callback(q.db.close)
  return Worker(q,{'runtime_token':'a'*64,'bot_token':'123:secret','disk_token':'disk-secret','smtp_password':'smtp-secret','recipient':'partner@example.test'},lambda x:None)
 def test_snapshot_restores_and_never_copies_credentials_or_local_autostart(self):
  with self.temp() as a,self.temp() as b:
   w=self.worker(a);r=w.runtime;w.q.set_setting('direction:7','dtf');w.q.set_setting('background_autostart','yes');w.q.set_setting('cluster_local:status','primary');w.q.accept_event('message','7:99');r.processing_event='message:7:99'
   state=r.snapshot();self.assertNotIn('secret',str(state));self.assertFalse(any(x['key']=='background_autostart' for x in state['tables']['settings']));self.assertFalse(any(x['key']=='7:99' for x in state['tables']['processed_updates']))
   self.assertTrue(any(x['key']=='7:99' for x in r.snapshot(done='message:7:99')['tables']['processed_updates']))
   backup=self.worker(b);backup.q.set_setting('background_autostart','no');backup.runtime.adopt(state,[])
   self.assertEqual(backup.q.setting('direction:7'),'dtf');self.assertEqual(backup.q.setting('background_autostart'),'no');self.assertEqual(backup.c['disk_token'],'disk-secret')
   self.assertFalse(backup.runtime.active)
   backup.q.set_setting('cluster_local:pending_config','{"config":{"recipient":"new@example.test"},"settings":{"automatic":"0"}}')
   backup.runtime.adopt(state,[]);self.assertEqual(backup.c['recipient'],'new@example.test');self.assertEqual(backup.q.setting('automatic'),'0')
 def test_guard_does_not_send_without_confirmed_lease(self):
  with self.temp() as a:
   r=self.worker(a).runtime;client=SimpleNamespace(send_message=AsyncMock(),send_file=AsyncMock());guard=GuardedClient(r,client)
   async def check():
    with self.assertRaises(LeaseLost):await guard.send_message(7,'test')
    client.send_message.assert_not_called();r.adopted=True;r.deadline=time.monotonic()+10
    await guard.send_message(7,'test');client.send_message.assert_awaited_once()
    r.deadline=0
    with self.assertRaises(LeaseLost):await guard.send_file(7,'test')
   asyncio.run(check())
 def test_upload_chunks_are_bounded_and_bytes_unchanged(self):
  import io
  data=b'x'*(3*1024*1024+15);progress=Mock();chunks=list(UploadReader(io.BytesIO(data),len(data),progress))
  self.assertEqual(b''.join(chunks),data);self.assertEqual(len(chunks),4);self.assertLessEqual(max(map(len,chunks)),1024*1024)
 def test_invalid_remote_cache_not_reused(self):
  with self.temp() as a:
   w=self.worker(a);w.transfer_cache.get=Mock(return_value={'remote':'disk:/test','size':20,'md5':'abc'});disk=SimpleNamespace(request=Mock(return_value={'size':21,'md5':'abc'}),public_link=Mock())
   self.assertIsNone(w.transfer_cache.reuse('id',disk));disk.public_link.assert_not_called()
 def test_mail_login_retry_reuses_verified_disk_file(self):
  import hashlib
  from unittest.mock import patch
  from core import Queue,UserError
  with self.temp() as a:
   q=Queue(a);self.resources.callback(q.db.close);q.join(11,'Branch');data=b'original bytes';row=q.add(11,1,11,'original.tif',len(data),time.time(),direction='workshop');path=q.path(row);path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(data);q.downloaded(row['id'],hashlib.sha256(data).hexdigest());bid=q.claim_immediate('partner@example.test',time.time(),'workshop')
   w=Worker(q,{'workshop_recipient':'partner@example.test','sender':'sender@example.test','disk_token':'test'},lambda x:None);uploads=[]
   class Disk:
    def __init__(self,t):self.last_verified={'size':len(data),'md5':hashlib.md5(data).hexdigest()}
    def upload(self,path,remote,progress):uploads.append(remote);return 'https://disk.yandex.ru/d/test'
    def request(self,*args,**kwargs):return self.last_verified
    def public_link(self,remote):return 'https://disk.yandex.ru/d/test'
   smtp=SimpleNamespace(send_message=Mock(),close=Mock())
   async def run():
    with patch('worker.Disk',Disk),patch('worker.smtp_connect',side_effect=UserError('login failed')):await w.process_batch(q.batch(bid))
    self.assertEqual(q.batch(bid)['state'],'collecting');q.set_setting('retry_at:'+bid,0)
    with patch('worker.Disk',Disk),patch('worker.smtp_connect',return_value=smtp):await w.process_batch(q.batch(bid))
   asyncio.run(run());self.assertEqual(len(uploads),1);self.assertEqual(q.batch(bid)['state'],'sent');smtp.send_message.assert_called_once()
 def test_snapshot_queues_missing_originals_for_takeover(self):
  import hashlib
  with self.temp() as a,self.temp() as b:
   w=self.worker(a);w.q.join(11,'Branch');data=b'original';row=w.q.add(11,1,11,'original.tif',len(data),time.time());path=w.q.path(row);path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(data);w.q.downloaded(row['id'],hashlib.sha256(data).hexdigest())
   backup=self.worker(b);backup.runtime.adopt(w.runtime.snapshot(),[]);restored=backup.q.file(row['id']);self.assertEqual(restored['state'],'queued');self.assertEqual(restored['message'],1);self.assertEqual(restored['chat'],11)
