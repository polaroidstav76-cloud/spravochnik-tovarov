"""Drain Cloudshop's print queue from a GitHub Actions runner."""

import base64
import json
import os
import smtplib
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen

from print_transport import MailUncertain, YandexDisk, build_archive, send_link
from print_dtf import DtfError, compose_dtf, preview_finished_canvas


CHUNK_SIZE = 4 * 1024**2


class InvalidPrintFile(ValueError):
    pass


def business_attachments(files):
    from PIL import Image

    attachments = []
    for _, name, source in files:
        try:
            with Image.open(source) as image:
                if image.format != "JPEG" or sorted(image.size) != [638, 1110]:
                    raise InvalidPrintFile("Визитки: замените файл на JPG 1110 × 638 пикселей.")
                if image.info.get("dpi") != (300, 300):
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
        data = json.dumps(body).encode() if body is not None else None
        endpoint = self.url + "/functions/v1/print-dispatch-worker?" + urlencode({"target": path})
        with urlopen(Request(endpoint, data=data, headers=headers, method=method), timeout=40) as response:
            payload = response.read()
        return payload if raw else (json.loads(payload) if payload else None)

    def claim(self):
        return self.request("/rest/v1/rpc/claim_print_dispatch", "POST", {})

    def update(self, job, **fields):
        query = urlencode({"order_id": "eq." + job["order_id"], "lease": "eq." + job["lease"]})
        rows = self.request("/rest/v1/print_dispatch_jobs?" + query, "PATCH", fields)
        if len(rows) != 1:
            raise RuntimeError("Право обработки заказа утрачено.")

    def before_data(self, job):
        self.request("/rest/v1/rpc/start_print_smtp", "POST", {
            "p_order": job["order_id"], "p_lease": job["lease"],
        })

    def download(self, order, index, length, target):
        with target.open("wb") as stream:
            for offset in range(0, length, CHUNK_SIZE):
                key = "/".join(quote(str(part), safe="") for part in (order["owner_id"], order["id"], index, offset))
                part = self.request("/storage/v1/object/print-reorders/" + key, raw=True)
                if len(part) != min(CHUNK_SIZE, length - offset):
                    raise ValueError("Размер сохранённой части отличается от ожидаемого.")
                stream.write(part)


def dispatch(db, disk, claimed):
    job, order = claimed["job"], claimed["order"]
    attachments = []
    subject = "Клаудшоп · Перезаказ"
    body = "Филиал: " + order["branch"]
    link = None
    try:
        if order.get("direction") == "dtf":
            if not job.get("dtf_approved"):
                with tempfile.TemporaryDirectory() as work:
                    root = Path(work)
                    files = []
                    for index, file in enumerate(order["files"]):
                        target = root / str(index)
                        db.download(order, index, file["size"], target)
                        files.append((file["name"], target, file["copies"]))
                    canvas, preview = root / "DTF.png", root / "preview.png"
                    if any(file.get("finished_canvas") for file in order["files"]):
                        if len(files) != 1 or files[0][2] != 1:
                            raise DtfError("Загрузите один готовый ДТФ-холст без дополнительных файлов.")
                        canvas = files[0][1]
                        preview_finished_canvas(canvas, preview)
                    else:
                        compose_dtf(files, canvas, preview)
                    disk.save_dtf(order["id"], canvas)
                    db.update(job, state="review", problem=None, attempts=0,
                              dtf_preview=base64.b64encode(preview.read_bytes()).decode("ascii"))
                return
            link = disk.publish_dtf(order["id"])
            subject = "Клаудшоп · ДТФ-печать"
        else:
            link, attachments, subject, body = prepare_standard(db, disk, order, subject, body)
        send_link(sender=os.environ["YANDEX_SMTP_USER"], password=os.environ["YANDEX_SMTP_PASSWORD"],
                  recipient=job["recipient"], dispatch_id=order["id"], subject=subject,
                  body=body, link=link, before_data=lambda: db.before_data(job), attachments=attachments)
    except (InvalidPrintFile, DtfError) as error:
        db.update(job, state="failed", problem=str(error))
    except MailUncertain:
        db.update(job, state="uncertain", problem="Проверьте письмо перед повтором")
    except (OSError, ValueError, RuntimeError, smtplib.SMTPException) as error:
        due = datetime.now(timezone.utc) + timedelta(minutes=min(60, 2 ** job["attempts"]))
        db.update(job, state="failed" if job["attempts"] >= 5 else "waiting",
                  problem=type(error).__name__, next_at=due.isoformat())
    else:
        db.update(job, state="sent", problem=None)


def prepare_standard(db, disk, order, subject, body):
    attachments = []
    link = None
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        files = []
        for index, file in enumerate(order["files"]):
            target = root / str(index)
            db.download(order, index, file["size"], target)
            files.append((order["branch"], file["name"], target))
        if order.get("direction") == "business":
            attachments = business_attachments(files)
            subject = "Клаудшоп · Визитки Мастерфото"
            body += f"\nТираж: {order['quantity']} шт.\nСторон: {order['sides']}"
        else:
            archive = root / "order.zip"
            build_archive(archive, files)
            link = disk.archive_link(order["id"], archive)
    return link, attachments, subject, body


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
