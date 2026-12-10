"""Drain Cloudshop's print queue from a GitHub Actions runner."""

import base64
import hashlib
import time
import json
import os
import smtplib
import tempfile
from math import isfinite
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from PIL import Image

from print_transport import MailUncertain, YandexDisk, build_archive, send_link
from print_dtf import DtfError, compose_dtf, preview_finished_canvas, convert_dtf_canvas_to_swop


CHUNK_SIZE = 4 * 1024**2


class InvalidPrintFile(ValueError):
    pass


def business_attachments(files):
    from PIL import Image

    attachments = []
    for _, name, source in files:
        if not name.lower().endswith(('.jpg','.jpeg')):
            raise InvalidPrintFile(f"{name}: Мастерфото принимает только JPG.")
        try:
            with Image.open(source) as image:
                if image.format != "JPEG" or any(abs(a-b)>1 for a,b in zip(sorted(image.size),[638,1110])):
                    raise InvalidPrintFile("Визитки: замените файл на JPG 1110 × 638 пикселей.")
                dpi=image.info.get("dpi") or (0,0)
                if len(dpi)!=2 or not all(abs(float(v)-300)<=1 for v in dpi):
                    raise InvalidPrintFile("Визитки: экспортируйте JPG с разрешением 300 dpi.")
                image.load()
        except (OSError, Image.DecompressionBombError):
            raise InvalidPrintFile("Визитки: JPG повреждён. Экспортируйте его заново.") from None
        attachments.append((name, source.read_bytes()))
    return attachments


class Supabase:
    def __init__(self):
        self.url = os.environ["SUPABASE_URL"].rstrip("/")
        self.key = os.environ["PRINT_WORKER_TOKEN"]

    def request(self, path, method="GET", body=None, raw=False):
        headers = {"x-print-worker-token": self.key}
        if body is not None:
            headers.update({"Content-Type": "application/json", "Prefer": "return=representation"})
        data = body if isinstance(body,bytes) else json.dumps(body).encode() if body is not None else None
        if isinstance(body,bytes): headers["Content-Type"]="application/octet-stream"
        endpoint = self.url + "/functions/v1/print-dispatch-worker?" + urlencode({"target": path})
        try:
            with urlopen(Request(endpoint, data=data, headers=headers, method=method), timeout=40) as response:
                payload = response.read()
        except HTTPError as error:
            if error.code in (400,409) and isinstance(body,bytes) and '/print-artifacts/' in path:
                prior=self.request(path,raw=True)
                if prior==body:return {}
                raise RuntimeError('Подготовленный файл отличается от сохранённой части.') from None
            raise
        return payload if raw else (json.loads(payload) if payload else None)

    def claim(self):
        return self.request("/rest/v1/rpc/claim_print_dispatch", "POST", {})

    def update(self, job, **fields):
        query = urlencode({"order_id": "eq." + job["order_id"], "lease": "eq." + job["lease"]})
        rows = self.request("/rest/v1/print_dispatch_jobs?" + query, "PATCH", fields)
        if len(rows) != 1:
            raise RuntimeError("Право обработки заказа утрачено.")
        job.update(fields)

    def artifact(self, job, name, source):
        object_name = f"{job['order_id']}/{job.get('revision', 1)}/{name}"
        with source.open('rb') as stream:
            index = 0
            while part := stream.read(CHUNK_SIZE):
                self.request('/storage/v1/object/print-artifacts/' + object_name + '/' + str(index), 'POST', part)
                index += 1
        return {'path': object_name, 'parts': index, 'size': source.stat().st_size, 'name': name}

    def finish_validation(self,job,problem=None):
        self.request('/rest/v1/rpc/finish_print_validation','POST',{'p_order':job['order_id'],'p_lease':job['lease'],'p_problem':problem})

    def before_data(self, job):
        self.request("/rest/v1/rpc/start_print_smtp", "POST", {
            "p_order": job["order_id"], "p_lease": job["lease"],
        })

    def download(self, order, index, length, target, on_chunk):
        with target.open("wb") as stream:
            for offset in range(0, length, CHUNK_SIZE):
                key = "/".join(quote(str(part), safe="") for part in (order["owner_id"], order["id"], index, offset))
                part = self.request("/storage/v1/object/print-reorders/" + key, raw=True)
                if len(part) != min(CHUNK_SIZE, length - offset):
                    raise ValueError("Размер сохранённой части отличается от ожидаемого.")
                stream.write(part)
                on_chunk(len(part))


def download_order(db, job, order, root):
    files = order["files"]
    total = sum(file["size"] for file in files)
    loaded, last = 0, 0
    db.update(job, phase="download", progress=0,speed_bps=None,eta_seconds=None)

    def on_chunk(size):
        nonlocal loaded, last
        loaded += size
        percent = loaded * 100 // total
        if percent >= last + 10 or percent == 100:
            db.update(job, phase="download", progress=percent)
            last = percent

    downloaded = []
    for index, file in enumerate(files):
        target = root / str(index)
        origin={'owner_id':file.get('source_owner',order['owner_id']),'id':file.get('source_order',order['id'])}
        db.download(origin, file.get('source_index',index), file["size"], target, on_chunk)
        db.update(job, phase="validate", progress=None,speed_bps=None,eta_seconds=None)
        validate_source(order['direction'],file,target)
        downloaded.append(target)
    return downloaded


def dispatch(db, disk, claimed):
    job, order = claimed["job"], claimed["order"]
    sources = order.get('sources') or [order]
    order = dict(order)
    order['files'] = [dict(file, source_owner=source['owner_id'], source_order=source['id'], source_index=index, branch=source['branch'])
                      for source in sources for index, file in enumerate(source['files'])]
    disk_id = hashlib.sha256(f"{order['id']}:{job.get('revision', 1)}".encode()).hexdigest()[:32]
    attachments = []
    subject = ""
    body = ""
    link = None
    started=time.monotonic();last_progress=-10
    def upload_progress(sent,total):
        nonlocal last_progress,started
        if sent==0:
            started=time.monotonic();last_progress=0;db.update(job,progress=0,speed_bps=None,eta_seconds=None);return
        percent=sent*100//max(1,total)
        if percent>=last_progress+5 or percent==100:
            elapsed=max(.1,time.monotonic()-started);speed=max(1,int(sent/elapsed));last_progress=percent
            db.update(job,progress=percent,speed_bps=speed,eta_seconds=int((total-sent)/speed))
    disk.progress=upload_progress
    try:
        if job.get('kind')=='validate':
            with tempfile.TemporaryDirectory() as work: download_order(db,job,order,Path(work))
            db.finish_validation(job)
            return
        cached=job.get('artifact') or {}
        if cached.get('mail_ready') and order.get('direction') not in ('business','dtf'):
            link=cached['link'];body=cached['body'];subject=""
        elif order.get("direction") == "dtf":
            if not job.get("dtf_approved"):
                with tempfile.TemporaryDirectory() as work:
                    root = Path(work)
                    targets = download_order(db, job, order, root)
                    files = [(file["name"], target, file["copies"])
                             for file, target in zip(order["files"], targets)]
                    db.update(job, phase="compose", progress=None)
                    canvas, preview = root / "DTF.png", root / "preview.png"
                    if any(file.get("finished_canvas") for file in order["files"]):
                        if len(files) != 1 or files[0][2] != 1:
                            raise DtfError("Загрузите один готовый ДТФ-холст без дополнительных файлов.")
                        canvas = files[0][1]
                        preview_finished_canvas(canvas, preview)
                    else:
                        layered=compose_dtf(files, canvas, preview)
                    swop_canvas=root/'DTF-SWOP.tif'
                    db.update(job,phase='convert',progress=None)
                    convert_dtf_canvas_to_swop(canvas,swop_canvas)
                    artifacts={'png':db.artifact(job,'canvas.png',canvas)}
                    artifacts['print_file']=db.artifact(job,'canvas-swop.tif',swop_canvas)
                    if not any(file.get('finished_canvas') for file in order['files']) and layered is not None:
                        artifacts['photoshop']=db.artifact(job,'canvas'+layered.suffix,layered)
                    photoshop_error=canvas.with_suffix('.photoshop-error.txt')
                    if photoshop_error.exists():artifacts['photoshop_error']=photoshop_error.read_text(encoding='utf-8')
                    db.update(job, phase="disk", progress=None)
                    disk.save_dtf(disk_id, swop_canvas)
                    finished=any(file.get('replacement_for') for file in order['files'])
                    if finished:
                        db.update(job,dtf_approved=True,artifact=artifacts,problem=None)
                    else:
                        db.update(job, state="review", phase=None, progress=None, problem=None, attempts=0,
                                  review_until=(datetime.now(timezone.utc)+timedelta(minutes=5)).isoformat(),artifact=artifacts,
                                  dtf_preview=base64.b64encode(preview.read_bytes()).decode("ascii"))
                if not job.get('dtf_approved'): return
            db.update(job, phase="publish", progress=None)
            link = disk.publish_dtf(disk_id)
            subject = ""
        else:
            link, attachments, subject, body = prepare_standard(db, disk, job, order, subject, body)
        body=letter_body(order,link,body)
        if order.get('direction')!='business':
            db.update(job,artifact={**(job.get('artifact') or {}),'link':link,'body':body,'subject':subject,'mail_ready':True})
        db.update(job, phase="mail", progress=None)
        send_link(sender=os.environ["YANDEX_SMTP_USER"], password=os.environ["YANDEX_SMTP_PASSWORD"],
                  recipient=job["recipient"], dispatch_id=order["id"], subject=subject,
                  body=body, link=link, before_data=lambda: db.before_data(job), attachments=attachments)
    except (InvalidPrintFile, DtfError) as error:
        if job.get('kind')=='validate':
            # Persist the rejection first; storage cleanup is best-effort and must
            # never leave an order stuck in "validating" if Storage refuses DELETE.
            db.finish_validation(job,str(error))
            for source in sources:
                for index,file in enumerate(source['files']):
                    for offset in range(0,file['size'],CHUNK_SIZE):
                        try:db.request('/storage/v1/object/print-reorders/'+source['owner_id']+'/'+source['id']+'/'+str(index)+'/'+str(offset),'DELETE')
                        except Exception as cleanup_error:print(f"Rejected upload cleanup failed for {source['id']}: {type(cleanup_error).__name__}")
        else: db.update(job, state="failed", problem=str(error))
    except MailUncertain:
        db.update(job, state="uncertain", problem="Проверьте письмо перед повтором")
    except (OSError, ValueError, RuntimeError, smtplib.SMTPException) as error:
        due = datetime.now(timezone.utc) + timedelta(minutes=1)
        db.update(job, state="failed" if job["attempts"] >= 10 else "waiting",
                  problem=problem_text(error), next_at=due.isoformat())
    else:
        db.update(job, state="sent", problem=None,eta_seconds=None)


def prepare_standard(db, disk, job, order, subject, body):
    attachments = []
    link = None
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        targets = download_order(db, job, order, root)
        files = [(file.get("branch",order["branch"]), file["name"], target)
                 for file, target in zip(order["files"], targets)]
        db.update(job, phase="compose", progress=None)
        if order.get("direction") == "business":
            attachments = business_attachments(files)
            subject = ""
            body += f"\nТираж: {order['quantity']} шт.\nСторон: {order['sides']}"
        else:
            archive = root / "order.zip"
            db.update(job, phase="disk", progress=None)
            disk_id=hashlib.sha256(f"{order['id']}:{job.get('revision',1)}".encode()).hexdigest()[:32]
            if order.get('direction')=='workshop':
                if len(files)!=1: raise InvalidPrintFile('Каждый файл мастерской отправляется отдельным заказом.')
                link=disk.original_link(disk_id,files[0][1],files[0][2])
            else:
                folder={'wideformat':'Широкоформатная печать','dtf':'ДТФ','workshop':'Мастерская','business':'Визитки'}.get(order['direction'],'Перезаказы')
                build_archive(archive,files,folder=folder)
                link = disk.archive_link(disk_id, archive)
    return link, attachments, subject, body


def validate_source(direction,file,path):
    with path.open('rb') as stream: head=stream.read(8)
    tiff=head[:4] in (b'II*\x00',b'MM\x00*',b'II+\x00',b'MM\x00+')
    if direction=='wideformat':
        if not file['name'].lower().endswith(('.tif','.tiff')) or not tiff:
            raise InvalidPrintFile(file['name']+': широкоформатная печать принимает только настоящий TIF или TIFF.')
        try:
            with Image.open(path) as source:dpi=source.info.get('dpi')
            if not dpi or len(dpi)<2 or any(not isfinite(float(v)) for v in dpi[:2]):raise ValueError
            measured=tuple(map(float,dpi[:2]));allowed=(40,150,200,300)
            if any(not any(abs(value-target)<=1 for target in allowed) for value in measured) or abs(measured[0]-measured[1])>1:
                raise InvalidPrintFile(f"{file['name']}: в TIF указано {measured[0]:g} × {measured[1]:g} dpi. Для широкоформатной печати допустимо 40, 150, 200 или 300 dpi.")
        except (OSError,ValueError,Image.DecompressionBombError):
            raise InvalidPrintFile(f"{file['name']}: не удалось прочитать DPI в TIFF. Пересохраните TIF с разрешением 40, 150, 200 или 300 dpi.") from None
    if direction=='dtf' and not (file['name'].lower().endswith('.png') and head==b'\x89PNG\r\n\x1a\n'):
        raise DtfError(file['name']+': для ДТФ нужен файл PNG с корректной сигнатурой. Пересохраните макет в PNG и загрузите заново.')
    if direction=='dtf':
        if file.get('finished_canvas'):
            with tempfile.TemporaryDirectory() as work: preview_finished_canvas(path,Path(work)/'preview.png')
        else:
            from print_bot.dtf_render import inspect_art
            from print_bot.core import UserError
            try:
                inspect_art(path,file['name'])
            except UserError as error: raise DtfError(str(error)) from error
    if direction=='business': business_attachments([('',file['name'],path)])

def letter_body(order,link,fallback):
    default='Здравствуйте!\nОтправляем файлы на печать. Скачать можно по ссылке:\n\n{link}\n\n{composition}\nЭто сообщение отправлено автоматически. Если есть проблемы с файлом, пожалуйста, напишите нам.'
    card='Здравствуйте! Распечатайте, пожалуйста, визитки ({sides}), количество {quantity} шт. Счёт на оплату отправьте на эту же почту. Спасибо. Это письмо отправлено автоматически. Если есть проблемы с файлом, пожалуйста, напишите нам.'
    text=order.get('letter') or (card if order['direction']=='business' else default)
    values={'link':link or '', 'quantity':order.get('quantity') or '', 'sides':'односторонние' if order.get('sides')==1 else 'двусторонние','composition':''}
    for key,value in values.items():text=text.replace('{'+key+'}',str(value))
    return text

def problem_text(error):
    if isinstance(error,smtplib.SMTPAuthenticationError): return 'Почта отклонила вход. Проверьте адрес отправителя и пароль приложения.'
    if isinstance(error,smtplib.SMTPRecipientsRefused): return 'Почта отклонила адрес партнёра. Проверьте получателя.'
    if isinstance(error,(TimeoutError,ConnectionError)): return 'Нет связи или истекло время ожидания. Повтор через минуту.'
    return str(error)[:350] if isinstance(error,RuntimeError) else type(error).__name__


def main():
    db = Supabase()
    disk = YandexDisk(os.environ["YANDEX_DISK_TOKEN"])
    for _ in range(10):
        claimed = db.claim()
        if not claimed:
            return
        dispatch(db, disk, claimed)


if __name__ == "__main__":
    main()
