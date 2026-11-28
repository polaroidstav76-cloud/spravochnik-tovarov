"""Bounded, durable per-order attempts. SMTP uncertainty is never auto-retried."""
import time
class RetryPolicy:
 def __init__(self,w):self.w=w;self.q=w.q
 def count(self,bid):return int(self.q.setting('send_attempts:'+bid,'0'))
 def allowed(self,bid):
  if self.q.setting('send_paused:'+bid,'0')=='1':return False
  if self.count(bid)>=10:
   self.failed(bid,self.q.batch(bid).get('error') or 'Не удалось завершить отправку.');return False
  return float(self.q.setting('retry_at:'+bid,'0'))<=time.time()
 def started(self,bid):self.q.set_setting('send_attempts:'+bid,self.count(bid)+1)
 def proof_only(self,bid):self.q.set_setting('send_attempts:'+bid,max(0,self.count(bid)-1))
 def failed(self,bid,reason):
  if self.count(bid)>=10:
   self.q.set_setting('send_paused:'+bid,'1');self.w.monitor.failure(bid,reason)
  else:self.q.set_setting('retry_at:'+bid,time.time()+60)
 def resume(self,bid):
  self.q.set_setting('send_cycle:'+bid,int(self.q.setting('send_cycle:'+bid,'0'))+1)
  self.q.set_setting('send_attempts:'+bid,'0');self.q.set_setting('send_paused:'+bid,'0');self.q.set_setting('retry_at:'+bid,'0')
