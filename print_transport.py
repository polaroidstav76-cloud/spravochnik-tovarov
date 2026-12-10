"""Yandex Disk and SMTP delivery for a prepared, immutable print package."""

import hashlib
import http.client
import json
import re
import shutil
import smtplib
import ssl
from email.message import EmailMessage
from email.policy import SMTP
from email.utils import formatdate
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from zipfile import ZIP_STORED, ZipFile, ZipInfo


class DiskError(RuntimeError):
    def __init__(self, status):
        self.status = status
        super().__init__(f"Яндекс Диск: HTTP {status}")


class MailUncertain(RuntimeError):
    """SMTP disconnected after DATA was attempted; check before retrying."""


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def build_archive(target, files, folder="Перезаказы"):
    """Write reproducible ZIP bytes so an interrupted upload can be retried."""
    entries = set()
    with ZipFile(target, mode="w", compression=ZIP_STORED, allowZip64=True) as archive:
        folder = re.sub(r"[/\\:\x00-\x1f]", "-", str(folder)).strip(" .") or "Перезаказы"
        for _branch, name, source in files:
            for component in (folder, name):
                if not component or component in {".", ".."} or re.search(r"[/\\:\x00-\x1f]", component):
                    raise ValueError("Недопустимое имя папки или файла.")
            stem, extension = source_name(name)
            entry = f"{folder}/{name}"
            number = 2
            while entry.casefold() in entries:
                entry = f"{folder}/{stem} ({number}){extension}"
                number += 1
            entries.add(entry.casefold())
            descriptor = ZipInfo(entry)
            descriptor.file_size = source.stat().st_size
            with source.open("rb") as original, archive.open(descriptor, mode="w", force_zip64=True) as destination:
                shutil.copyfileobj(original, destination, length=1024 * 1024)


def source_name(name):
    stem, separator, suffix = name.rpartition(".")
    return (stem, separator + suffix) if stem else (name, "")


class YandexDisk:
    def __init__(self, token, folder="Cloudshop-Pererezakazi"):
        if not token or not folder or "/" in folder or folder in {".", ".."}:
            raise ValueError("Укажите доступ к Яндекс Диску и имя папки.")
        self.token = token
        self.folder = folder
        self.progress = None
        self.opener = build_opener(NoRedirect())

    def request(self, method, suffix="", **params):
        url = "https://cloud-api.yandex.net/v1/disk/resources" + suffix + "?" + urlencode(params)
        request = Request(url, method=method, headers={"Authorization": f"OAuth {self.token}"})
        try:
            with self.opener.open(request, timeout=30) as response:
                data = response.read()
        except HTTPError as error:
            raise DiskError(error.code) from None
        return json.loads(data) if data else {}

    def resource(self, path):
        try:
            return self.request("GET", path=path, fields="type,size,sha256,public_url")
        except DiskError as error:
            if error.status != 404:
                raise
            return None

    def ensure_folder(self):
        path = f"disk:/{self.folder}"
        try:
            self.request("PUT", path=path)
        except DiskError as error:
            if error.status != 409 or (self.resource(path) or {}).get("type") != "dir":
                raise

    def upload(self, href, archive, size, content_type="application/zip"):
        url = urlsplit(href)
        if url.scheme != "https" or not url.hostname or url.username or url.password:
            raise ValueError("Яндекс Диск вернул неверный адрес загрузки.")
        connection = http.client.HTTPSConnection(url.hostname, port=url.port, timeout=120)
        try:
            target = url.path + ("?" + url.query if url.query else "")
            if self.progress:self.progress(0,size)
            with archive.open("rb") as stream:
                def blocks():
                    sent=0
                    while chunk:=stream.read(1024*1024):
                        yield chunk
                        sent+=len(chunk)
                        if self.progress:self.progress(sent,size)
                connection.request("PUT", target, body=blocks(), headers={
                    "Content-Length": str(size),
                    "Content-Type": content_type,
                })
                with connection.getresponse() as response:
                    if response.status not in (200, 201, 202, 204):
                        raise DiskError(response.status)
        finally:
            connection.close()

    def archive_link(self, dispatch_id, archive):
        if not re.fullmatch(r"[a-f0-9]{32}", dispatch_id):
            raise ValueError("Недопустимый номер отправки.")
        path = f"disk:/{self.folder}/{dispatch_id}.zip"
        size = archive.stat().st_size
        with archive.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        self.ensure_folder()
        saved = self.resource(path)
        if saved is None:
            href = self.request("GET", "/upload", path=path, overwrite="false")["href"]
            self.upload(href, archive, size)
            saved = self.resource(path)
        if saved is None:
            raise RuntimeError("Яндекс Диск ещё не подтвердил загрузку архива.")
        if saved.get("size") != size or saved.get("sha256") != digest:
            raise RuntimeError("Архив на Яндекс Диске отличается от подготовленного.")
        if not saved.get("public_url"):
            self.request("PUT", "/publish", path=path)
            saved = self.resource(path) or {}
        link = saved.get("public_url")
        if not link or urlsplit(link).scheme != "https":
            raise RuntimeError("Яндекс Диск ещё не выдал ссылку.")
        return link

    def original_link(self, dispatch_id, name, original):
        # Reuse the same integrity-checked publication without wrapping the document in ZIP.
        path=f"disk:/{self.folder}/{dispatch_id}-{name}"
        if '/' in name or '\\' in name or not re.fullmatch(r"[a-f0-9]{32}",dispatch_id):raise ValueError('Недопустимое имя файла.')
        size=original.stat().st_size
        with original.open('rb') as stream:digest=hashlib.file_digest(stream,'sha256').hexdigest()
        self.ensure_folder();saved=self.resource(path)
        if saved is None:
            self.upload(self.request('GET','/upload',path=path,overwrite='false')['href'],original,size,'application/octet-stream')
            saved=self.resource(path)
        if not saved or saved.get('size')!=size or saved.get('sha256')!=digest:raise RuntimeError('Диск не подтвердил целостность оригинала.')
        if not saved.get('public_url'):
            self.request('PUT','/publish',path=path);saved=self.resource(path) or {}
        link=saved.get('public_url')
        if not link or urlsplit(link).scheme!='https':raise RuntimeError('Диск ещё не выдал ссылку на оригинал.')
        return link

    def dtf_path(self, dispatch_id):
        if not re.fullmatch(r"[a-f0-9]{32}", dispatch_id):
            raise ValueError("Недопустимый номер отправки.")
        return f"disk:/{self.folder}/{dispatch_id}-DTF.tif"

    def save_dtf(self, dispatch_id, canvas):
        path = self.dtf_path(dispatch_id)
        self.ensure_folder()
        with canvas.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        size = canvas.stat().st_size
        remote = self.resource(path)
        if not remote:
            href = self.request("GET", "/upload", path=path, overwrite="false")["href"]
            self.upload(href, canvas, size, "image/tiff")
            remote = self.resource(path)
        if not remote or remote.get("size") != size or remote.get("sha256") != digest:
            raise RuntimeError("Яндекс Диск не подтвердил целостность ДТФ-холста.")

    def publish_dtf(self, dispatch_id):
        path = self.dtf_path(dispatch_id)
        remote = self.resource(path)
        if not remote:
            raise RuntimeError("ДТФ-холст не найден на Яндекс Диске.")
        if not remote.get("public_url"):
            self.request("PUT", "/publish", path=path)
            remote = self.resource(path) or {}
        link = remote.get("public_url")
        if not link or urlsplit(link).scheme != "https":
            raise RuntimeError("Яндекс Диск не выдал ссылку на ДТФ-холст.")
        return link


def send_link(*, sender, password, recipient, dispatch_id, subject, body, link, before_data, attachments=()):
    """Persist the sending state in before_data; success means SMTP accepted DATA."""
    if not re.fullmatch(r"[a-f0-9]{32}", dispatch_id):
        raise ValueError("Недопустимый номер отправки.")
    for address in (sender, recipient):
        if not re.fullmatch(r"[^\s@<>(),;:\\]+@[^\s@<>(),;:\\]+\.[^\s@<>(),;:\\]+", address):
            raise ValueError("Укажите один действительный почтовый адрес.")
    message = EmailMessage(policy=SMTP)
    message["From"] = sender
    message["To"] = recipient
    if subject:
        message["Subject"] = subject
    message["Date"] = formatdate(usegmt=True)
    message["Message-ID"] = f"<cloudshop-{dispatch_id}@{sender.rsplit('@', 1)[1]}>"
    if link:
        body = body.replace("{link}", link) if "{link}" in body else f"{body}\n\n{link}"
    message.set_content(body)
    for name, data in attachments:
        message.add_attachment(data, maintype="image", subtype="jpeg", filename=name)
    with smtplib.SMTP_SSL("smtp.yandex.ru", 465, timeout=30, context=ssl.create_default_context()) as client:
        client.login(sender, password)
        for command, address in ((client.mail, sender), (client.rcpt, recipient)):
            code, response = command(address)
            if code not in (250, 251):
                raise smtplib.SMTPResponseException(code, response)
        before_data()
        try:
            code, response = client.data(message.as_bytes())
        except (OSError, smtplib.SMTPServerDisconnected):
            raise MailUncertain("Ответ почты неизвестен. Проверьте письмо перед повтором.") from None
        if code != 250:
            raise smtplib.SMTPDataError(code, response)
        # DATA is already accepted. A disconnect on QUIT must not trigger a resend.
        client.close()
