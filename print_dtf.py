"""Compose a 300 DPI DTF roll without cropping or mirroring the artwork."""

from dataclasses import dataclass
from math import isfinite

from PIL import Image


DPI = 300
WIDTH = 6614
MIN_HEIGHT = 5906
MARGIN = 59
MAX_SOURCE_PIXELS = 80_000_000
MAX_CANVAS_PIXELS = 240_000_000


class DtfError(ValueError):
    pass


def preview_finished_canvas(source, preview):
    previous_limit = Image.MAX_IMAGE_PIXELS
    Image.MAX_IMAGE_PIXELS = MAX_CANVAS_PIXELS
    try:
        with Image.open(source) as canvas:
            dpi = canvas.info.get("dpi", (0, 0))
            if (canvas.format != "PNG" or getattr(canvas, "n_frames", 1) != 1
                    or canvas.width != WIDTH or canvas.height < MIN_HEIGHT
                    or canvas.width * canvas.height > MAX_CANVAS_PIXELS
                    or not all(abs(value - DPI) < 1 for value in dpi)):
                raise DtfError("Готовый холст: сохраните PNG шириной 6614 px, длиной от 5906 px, 300 dpi.")
            if "A" not in canvas.getbands() and "transparency" not in canvas.info:
                raise DtfError("Готовый холст: сохраните PNG с прозрачностью.")
            with canvas.convert("RGBA") as display:
                display.thumbnail((720, 1320))
                display.save(preview, format="PNG")
    except (OSError, Image.DecompressionBombError) as error:
        raise DtfError("Готовый холст не читается. Сохраните PNG заново.") from error
    finally:
        Image.MAX_IMAGE_PIXELS = previous_limit


@dataclass
class Artwork:
    path: object
    width: int
    height: int


def inspect_image(path, name, override=None):
    try:
        with Image.open(path) as source:
            if source.format not in {"PNG", "TIFF", "PSD"} or getattr(source, "n_frames", 1) != 1:
                raise DtfError(f"{name}: экспортируйте макет в PNG или одностраничный TIFF.")
            if source.width * source.height > MAX_SOURCE_PIXELS:
                raise DtfError(f"{name}: макет слишком большой. Разделите его на отдельные принты.")
            if override is not None and (type(override) is not int or not 36 <= override <= 2400):
                raise DtfError(f"{name}: укажите действительный DPI от 36 до 2400.")
            dpi = (override, override) if override is not None else source.info.get("dpi")
            if not dpi or len(dpi) != 2 or not all(isfinite(float(v)) and float(v) > 0 for v in dpi):
                raise DtfError(f"{name}: в файле нет DPI. Укажите исходный DPI в форме или пересохраните макет с DPI.")
            width, height = (max(1, round(n * DPI / float(d))) for n, d in zip(source.size, dpi))
            if width * height > MAX_SOURCE_PIXELS:
                raise DtfError(f"{name}: физический размер слишком большой для ДТФ.")
            if min(width, height) > WIDTH - 2 * MARGIN:
                raise DtfError(f"{name}: ни одна сторона не помещается в рабочую ширину 55 см.")
            return Artwork(path, width, height)
    except (OSError, Image.DecompressionBombError) as error:
        raise DtfError(f"{name}: файл не читается. Экспортируйте его заново в PNG.") from error


def layout(items, gap):
    shelves = []
    placed = []
    bottom = MARGIN
    for art in items:
        options = [(art.width, art.height, False)]
        if art.width != art.height:
            options.append((art.height, art.width, True))
        candidates = []
        for width, height, rotate in options:
            if width + 2 * MARGIN > WIDTH:
                continue
            candidates.append((bottom + height, -width, len(shelves), width, height, rotate))
            for index, (right, top, row_height) in enumerate(shelves):
                if height <= row_height and right + gap + width <= WIDTH - MARGIN:
                    candidates.append((bottom, right + gap + width, index, width, height, rotate))
        _, _, index, width, height, rotate = min(candidates)
        if index == len(shelves):
            x, y = MARGIN, bottom
            shelves.append((x + width, y, height))
            bottom = y + height + gap
        else:
            right, y, row_height = shelves[index]
            x = right + gap
            shelves[index] = (x + width, y, row_height)
        placed.append((art, x, y, rotate))
    return bottom - gap + MARGIN, placed


def compose_dtf(files, target, preview, overrides=None, valid=lambda: True, progress=None):
    """Use exactly Telegram v0.17 nesting, streaming renderer and layered export."""
    import json
    import tempfile
    from pathlib import Path
    from dataclasses import asdict
    from print_bot.core import UserError
    from print_bot.dtf_layout import Print, arrange
    from print_bot.dtf_render import inspect_art, render_png
    from print_bot.dtf_psd import export_psd
    if not files or any(type(count) is not int or count < 1 for _, _, count in files) or sum(count for _, _, count in files)>5000:
        raise DtfError("Допустимо от 1 до 5000 копий ДТФ.")
    try:
        with tempfile.TemporaryDirectory() as work:
            items, sources, rows = [], {}, []
            for index, (name, source, count) in enumerate(files):
                source=Path(source)
                override=overrides[index] if overrides else None
                if override is not None:
                    if type(override) is not int or not 36<=override<=2400: raise DtfError("Проверьте исходный DPI.")
                    normalized=Path(work)/f'{index}.png'
                    with Image.open(source) as image: image.save(normalized,format="PNG",dpi=(override,override))
                    source=normalized
                info=inspect_art(source)
                rows.append({'id':index,'name':name,'copies':count,'path':source})
                for copy in range(count):
                    key=f'{index}:{copy}';items.append(Print(key,info['width'],info['height']));sources[key]=source
            layout=arrange(items,56,50)
            render_png(target,layout,sources,valid=valid,progress=progress)
            Path(target).with_suffix('.layout.json').write_text(json.dumps(asdict(layout)))
            Path(preview).write_bytes(Path(target).with_suffix('.preview.png').read_bytes())
            class Queue:
                def batch_files(self,bid): return rows
                def path(self,row): return row['path']
            try:
                return export_psd(Queue(),'web',target)
            except UserError as error:
                # As in the bot, an oversized Photoshop download must not invalidate a valid PNG.
                Path(target).with_suffix('.photoshop-error.txt').write_text(str(error),encoding='utf-8')
                return None
    except UserError as error:
        raise DtfError(str(error)) from error
