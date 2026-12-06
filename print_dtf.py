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


def compose_dtf(files, target, preview, overrides=None):
    items = []
    if not files or sum(count for _, _, count in files) > 5000:
        raise DtfError("Разделите заказ ДТФ. Допустимо от 1 до 5000 копий.")
    for index, (name, path, count) in enumerate(files):
        if not isinstance(count, int) or not 1 <= count <= 5000:
            raise DtfError(f"{name}: проверьте число копий.")
        items.extend([inspect_image(path, name, overrides[index] if overrides else None)] * count)
    candidates = (
        (height, -gap, placed) for gap in (59, 118, 177, 236)
        for ordered in (items, sorted(items, key=lambda art: max(art.width, art.height), reverse=True))
        for height, placed in (layout(ordered, gap),)
    )
    occupied, _, placements = min(candidates, key=lambda item: item[:2])
    output_height = max(MIN_HEIGHT, occupied)
    if WIDTH * output_height > MAX_CANVAS_PIXELS:
        raise DtfError("Холст слишком длинный. Разделите заказ ДТФ на несколько заказов.")
    with Image.new("RGBA", (WIDTH, output_height)) as canvas:
        previous = None
        artwork = None
        try:
            for art, x, y, rotate in placements:
                if art.path != previous:
                    if artwork is not None:
                        artwork.close()
                    with Image.open(art.path) as source:
                        artwork = source.convert("RGBA")
                    if artwork.size != (art.width, art.height):
                        resized = artwork.resize((art.width, art.height), Image.Resampling.LANCZOS)
                        artwork.close()
                        artwork = resized
                    previous = art.path
                if rotate:
                    with artwork.transpose(Image.Transpose.ROTATE_90) as rotated:
                        canvas.paste(rotated, (x, y))
                else:
                    canvas.paste(artwork, (x, y))
            canvas.save(target, format="PNG", dpi=(DPI, DPI))
            canvas.thumbnail((720, 1320))
            canvas.save(preview, format="PNG")
        finally:
            if artwork is not None:
                artwork.close()
