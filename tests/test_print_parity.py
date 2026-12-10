"""Offline acceptance checks: no partner email or production order is created."""
import os,tempfile,unittest,smtplib
from pathlib import Path
from unittest.mock import patch
from PIL import Image
import print_worker as worker
from print_transport import MailUncertain

class Database:
 def __init__(self,data):self.data=data;self.events=[];self.finished=[]
 def update(self,job,**fields):job.update(fields);self.events.append(dict(fields))
 def download(self,order,index,length,target,progress):target.write_bytes(self.data);progress(len(self.data))
 def artifact(self,job,name,source):return {'path':name,'parts':1,'name':name,'size':source.stat().st_size}
 def before_data(self,job):self.events.append({'state':'sending'})
 def finish_validation(self,job,problem=None):self.finished.append(problem)
 def request(self,*args):self.events.append({'delete':args})
class Disk:
 def __init__(self):self.archives=0;self.originals=0;self.dtf=0
 def archive_link(self,id,path):self.archives+=1;return 'https://example.invalid/archive'
 def original_link(self,id,name,path):self.originals+=1;return 'https://example.invalid/original'
 def save_dtf(self,id,path):self.dtf+=1
 def publish_dtf(self,id):return 'https://example.invalid/dtf'
class Acceptance(unittest.TestCase):
 def setUp(self):
  self.environment=patch.dict(os.environ,{'YANDEX_SMTP_USER':'test@example.invalid','YANDEX_SMTP_PASSWORD':'test'});self.environment.start();self.addCleanup(self.environment.stop)
 def packet(self,direction,data,kind='dispatch',attempts=1):
  o={'id':'a'*32,'owner_id':'user','branch':'Branch','direction':direction,'files':[{'name':'one.bin','size':len(data),'copies':1}]}
  j={'order_id':o['id'],'lease':'lease','recipient':'test@example.invalid','kind':kind,'attempts':attempts,'revision':1,'artifact':{}}
  return Database(data),Disk(),{'job':j,'order':o}
 def test_workshop_sends_original_not_zip_and_reuses_prepared_link_after_mail_failure(self):
  db,disk,p=self.packet('workshop',b'original-document')
  with patch.object(worker,'send_link',side_effect=smtplib.SMTPAuthenticationError(535,b'bad')) as send:
   worker.dispatch(db,disk,p);self.assertEqual(disk.originals,1);self.assertEqual(disk.archives,0)
   self.assertEqual(p['job']['state'],'waiting');self.assertIn('пароль приложения',p['job']['problem'])
   worker.dispatch(db,disk,p);self.assertEqual(disk.originals,1);self.assertEqual(send.call_count,2)
 def test_uncertain_smtp_does_not_turn_into_automatic_retry(self):
  db,disk,p=self.packet('workshop',b'original')
  with patch.object(worker,'send_link',side_effect=MailUncertain('unknown')):worker.dispatch(db,disk,p)
  self.assertEqual(p['job']['state'],'uncertain')
 def test_tenth_transient_failure_pauses(self):
  db,disk,p=self.packet('workshop',b'original',attempts=10)
  with patch.object(worker,'send_link',side_effect=TimeoutError()):worker.dispatch(db,disk,p)
  self.assertEqual(p['job']['state'],'failed')
 def test_invalid_signature_is_rejected_and_deleted_without_email(self):
  db,disk,p=self.packet('wideformat',b'not a TIFF','validate')
  with patch.object(worker,'send_link') as send:worker.dispatch(db,disk,p);send.assert_not_called()
  self.assertIn('настоящий TIF',db.finished[0]);self.assertTrue(any('delete' in e for e in db.events))
 def test_validation_rejection_survives_storage_cleanup_failure(self):
  db,disk,p=self.packet('wideformat',b'not a TIFF','validate')
  with patch.object(db,'request',side_effect=RuntimeError('Storage rejected DELETE')):
   worker.dispatch(db,disk,p)
  self.assertIn('настоящий TIF',db.finished[0]);self.assertEqual(len(db.finished),1)
 def test_card_validation_and_two_attachments_one_mail(self):
  import io
  b=io.BytesIO();Image.new('RGB',(1110,638),'white').save(b,format='JPEG',dpi=(300,300));data=b.getvalue()
  db,disk,p=self.packet('business',data);p['order'].update(sides=2,quantity=310);p['order']['files'][0]['name']='card.jpg'
  p['order']['files']*=2
  with patch.object(worker,'send_link') as send:worker.dispatch(db,disk,p)
  self.assertEqual(len(send.call_args.kwargs['attachments']),2);self.assertIsNone(send.call_args.kwargs['link']);self.assertEqual(send.call_args.kwargs['subject'],'');self.assertIn('310',send.call_args.kwargs['body']);self.assertEqual(disk.archives,0)
 def test_wideformat_allows_only_tiff_at_approved_resolutions(self):
  import io
  with tempfile.TemporaryDirectory() as work:
   path=Path(work)/'art.tif'
   for dpi in (40,150,200,300):
    Image.new('RGB',(4,4),'black').save(path,format='TIFF',dpi=(dpi,dpi))
    worker.validate_source('wideformat',{'name':'art.tif'},path)
   Image.new('RGB',(4,4),'black').save(path,format='TIFF',dpi=(72,72))
   with self.assertRaisesRegex(worker.InvalidPrintFile,'40, 150, 200 или 300'):
    worker.validate_source('wideformat',{'name':'art.tif'},path)
   with self.assertRaisesRegex(worker.InvalidPrintFile,'TIF или TIFF'):
    worker.validate_source('wideformat',{'name':'art.png'},path)
 def test_dtf_rejects_non_png_and_workshop_accepts_any_format(self):
  with tempfile.TemporaryDirectory() as work:
   path=Path(work)/'art.tif';Image.new('RGB',(2,2)).save(path,format='TIFF',dpi=(300,300))
   with self.assertRaisesRegex(worker.DtfError,'PNG'):
    worker.validate_source('dtf',{'name':'art.tif'},path)
   worker.validate_source('workshop',{'name':'art.anything'},path)
 def test_dtf_duplicate_names_preserve_both_files_and_enter_timed_review(self):
  import io
  b=io.BytesIO();Image.new('RGBA',(100,150),(255,0,0,100)).save(b,format='PNG',dpi=(300,300));data=b.getvalue()
  db,disk,p=self.packet('dtf',data);p['order']['files']=[{'name':'same.png','size':len(data),'copies':2},{'name':'same.png','size':len(data),'copies':1}]
  def compose(files,canvas,preview,*args):
   self.assertEqual([f[2] for f in files],[2,1]);canvas.write_bytes(b'canvas');preview.write_bytes(b'preview');psd=canvas.with_suffix('.psd');psd.write_bytes(b'8BPS');return psd
  def convert(source,target):target.write_bytes(b'CMYK TIFF')
  with patch.object(worker,'compose_dtf',side_effect=compose),patch.object(worker,'convert_dtf_canvas_to_swop',side_effect=convert),patch.object(worker,'send_link') as send:worker.dispatch(db,disk,p);send.assert_not_called()
  self.assertEqual(p['job']['state'],'review');self.assertIn('review_until',p['job']);self.assertIn('photoshop',p['job']['artifact'])
 def test_shared_wideformat_sources_produce_one_email(self):
  import io
  buffer=io.BytesIO();Image.new('RGB',(4,4),'black').save(buffer,format='TIFF',dpi=(300,300));data=buffer.getvalue()
  db,disk,p=self.packet('wideformat',data)
  first=dict(p['order']);first['files']=[{'name':'one.tif','size':len(data),'copies':1}]
  second={**first,'id':'b'*32,'owner_id':'other','branch':'Тухачевского 26/10','files':[{'name':'two.tif','size':len(data),'copies':1}]}
  p['order']['sources']=[first,second]
  with patch.object(worker,'send_link') as send:worker.dispatch(db,disk,p)
  send.assert_called_once();self.assertEqual(send.call_args.kwargs['subject'],'');self.assertNotIn('one.tif',send.call_args.kwargs['body']);self.assertNotIn('two.tif',send.call_args.kwargs['body']);self.assertNotIn('Тухачевского',send.call_args.kwargs['body']);self.assertEqual(disk.archives,1)
 def test_replacement_is_sent_without_layout_or_second_review(self):
  db,disk,p=self.packet('dtf',b'\x89PNG\r\n\x1a\n');p['order']['files'][0].update(name='fixed.png',finished_canvas=True,replacement_for='a'*32)
  def preview(source,target):target.write_bytes(b'preview')
  def convert(source,target):target.write_bytes(b'CMYK TIFF')
  with patch.object(worker,'preview_finished_canvas',side_effect=preview),patch.object(worker,'convert_dtf_canvas_to_swop',side_effect=convert),patch.object(worker,'compose_dtf',side_effect=AssertionError('Replacement must not be arranged again')),patch.object(worker,'send_link') as send:
   worker.dispatch(db,disk,p);send.assert_called_once()
  self.assertEqual(p['job']['state'],'sent');self.assertEqual(disk.dtf,1)
 def test_real_branch_slash_becomes_safe_folder_without_changing_original_filename(self):
  from zipfile import ZipFile
  from print_transport import build_archive
  with tempfile.TemporaryDirectory() as work:
   root=Path(work);source=root/'source';source.write_bytes(b'original')
   build_archive(root/'out.zip',[('Тухачевского 26/4','original.tif',source)],folder='Широкоформатная печать')
   with ZipFile(root/'out.zip') as archive:
    self.assertEqual(archive.namelist(),['Широкоформатная печать/original.tif']);self.assertEqual(archive.read(archive.namelist()[0]),b'original')
 def test_only_wideformat_composition_is_in_partner_letter(self):
  order={'direction':'dtf','branch':'Branch','files':[{'name':'private.png'}]}
  self.assertNotIn('private.png',worker.letter_body(order,'https://example.invalid',''))
  order['direction']='wideformat';self.assertNotIn('private.png',worker.letter_body(order,'https://example.invalid',''))

if __name__=='__main__':unittest.main()
