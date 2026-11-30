"""Verified transfer reuse across mail retries; keyed by the exact order contents."""
import hashlib,json
class TransferCache:
 def __init__(self,w):
  self.w=w;self.q=w.q
  with self.q.lock,self.q.db:self.q.db.execute('create table if not exists transfer_cache(batch text primary key,fingerprint text,remote text,link text,size integer,md5 text)')
 def fingerprint(self,bid):
  b=self.q.batch(bid);proof=self.w.dtf_review.get(bid) if b['direction']=='dtf' else None
  return hashlib.sha256(json.dumps([[(r['id'],r['sha256'],r['copies']) for r in self.q.batch_files(bid)],b.get('manual_revision',0),proof['sha'] if proof else None]).encode()).hexdigest()
 def get(self,bid):
  with self.q.lock:r=self.q.db.execute('select * from transfer_cache where batch=?',(bid,)).fetchone()
  return dict(r) if r and r['fingerprint']==self.fingerprint(bid) else None
 def save(self,bid,remote,link,meta):
  if not isinstance(meta,dict) or not isinstance(meta.get('size'),int) or not isinstance(meta.get('md5'),str):return
  with self.q.lock,self.q.db:self.q.db.execute('insert or replace into transfer_cache values(?,?,?,?,?,?)',(bid,self.fingerprint(bid),remote,link,meta['size'],meta['md5']))
 def reuse(self,bid,disk):
  r=self.get(bid)
  if not r:return None
  metadata=disk.request('GET','/resources',path=r['remote'],fields='size,md5,public_url')
  if metadata.get('size')!=r['size'] or metadata.get('md5')!=r['md5']:return None
  return r['remote'],disk.public_link(r['remote'])
