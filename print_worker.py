"""Drain Cloudshop's print queue from a GitHub Actions runner."""

import json
import os
import smtplib
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen

from print_transport import MailUncertain, YandexDisk, build_archive, send_link


CHUNK_SIZE = 4 * 1024**2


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
    try:
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            files = []
            for index, file in enumerate(order["files"]):
                target = root / str(index)
                db.download(order, index, file["size"], target)
                files.append((order["branch"], file["name"], target))
            archive = root / "order.zip"
            build_archive(archive, files)
            link = disk.archive_link(order["id"], archive)
        send_link(sender=os.environ["YANDEX_SMTP_USER"], password=os.environ["YANDEX_SMTP_PASSWORD"],
                  recipient=job["recipient"], dispatch_id=order["id"], subject="Клаудшоп · Перезаказ",
                  body="Филиал: " + order["branch"], link=link, before_data=lambda: db.before_data(job))
    except MailUncertain:
        db.update(job, state="uncertain", problem="Проверьте письмо перед повтором")
    except (OSError, ValueError, RuntimeError, smtplib.SMTPException) as error:
        due = datetime.now(timezone.utc) + timedelta(minutes=min(60, 2 ** job["attempts"]))
        db.update(job, state="failed" if job["attempts"] >= 5 else "waiting",
                  problem=type(error).__name__, next_at=due.isoformat())
    else:
        db.update(job, state="sent", problem=None)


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
