import asyncio,tempfile,time,unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock,Mock
from worker import Worker
from failover import GuardedClient,LeaseLost
from services import UploadReader
class FailoverTests(unittest.TestCase):
 def worker(self,root):
  from core import Queue
  return Worker(Queue(root),{'runtime_token':'a'*64,'bot_token':'123:secret','disk_token':'disk-secret','smtp_password':'smtp-secret','recipient':'partner@example.test'},lambda x:None)
 def test_snapshot_restores_and_never_copies_credentials_or_local_autostart(self):
  with tempfile.TemporaryDirectory() as a,tempfile.TemporaryDirectory() as b:
   w=self.worker(a);r=w.runtime;w.q.set_setting('direction:7','dtf');w.q.set_setting('background_autostart','yes');w.q.set_setting('cluster_local:status','primary');w.q.accept_event('message','7:99');r.processing_event='message:7:99'
   state=r.snapshot();self.assertNotIn('secret',str(state));self.assertFalse(any(x['key']=='background_autostart' for x in state['tables']['settings']));self.assertFalse(any(x['key']=='7:99' for x in state['tables']['processed_updates']))
   self.assertTrue(any(x['key']=='7:99' for x in r.snapshot(done='message:7:99')['tables']['processed_updates']))
   backup=self.worker(b);backup.q.set_setting('background_autostart','no');backup.runtime.adopt(state,[])
   self.assertEqual(backup.q.setting('direction:7'),'dtf');self.assertEqual(backup.q.setting('background_autostart'),'no');self.assertEqual(backup.c['disk_token'],'disk-secret')
   self.assertFalse(backup.runtime.active)
 def test_guard_does_not_send_without_confirmed_lease(self):
  with tempfile.TemporaryDirectory() as a:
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
  with tempfile.TemporaryDirectory() as a:
   w=self.worker(a);w.transfer_cache.get=Mock(return_value={'remote':'disk:/test','size':20,'md5':'abc'});disk=SimpleNamespace(request=Mock(return_value={'size':21,'md5':'abc'}),public_link=Mock())
   self.assertIsNone(w.transfer_cache.reuse('id',disk));disk.public_link.assert_not_called()
