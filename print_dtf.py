"""Compose a 300 DPI DTF roll without cropping or mirroring the artwork."""

from dataclasses import dataclass
import io
import os
import tempfile
from pathlib import Path

from PIL import Image,ImageCms


DPI = 300
WIDTH = 6614
MIN_HEIGHT = 5906
MARGIN = 59
MAX_SOURCE_PIXELS = 80_000_000
MAX_CANVAS_PIXELS = 240_000_000


class DtfError(ValueError):
    pass


def convert_dtf_canvas_to_swop(source,target,profile_path=None):
    """Convert the finished transparent DTF sheet to CMYK SWOP TIFF, band by band."""
    try:
        import numpy as np
        import tifffile
        profile_path=Path(profile_path or os.environ['USWEBCOATEDSWOP_ICC'])
        icc=profile_path.read_bytes()
        destination=ImageCms.ImageCmsProfile(io.BytesIO(icc))
        if destination.profile.profile_description not in ('U.S. Web Coated (SWOP) v2','US Web Coated (SWOP) v2'):
            raise DtfError('Установлен неверный цветовой профиль ДТФ. Нужен U.S. Web Coated (SWOP) v2.')
        source=Path(source);target=Path(target)
        with Image.open(source) as image:
            if image.format!='PNG' or image.width*image.height>MAX_CANVAS_PIXELS:
                raise DtfError('Для конвертации ДТФ нужен PNG-холст допустимого размера.')
            image.load()
            embedded=image.info.get('icc_profile')
            input_profile=ImageCms.ImageCmsProfile(io.BytesIO(embedded)) if embedded else ImageCms.createProfile('sRGB')
            dpi=image.info.get('dpi',(DPI,DPI))
            with tempfile.TemporaryDirectory(dir=target.parent,prefix='swop-') as work:
                raw=Path(work)/'cmyka.raw'
                pixels=np.memmap(raw,dtype=np.uint8,mode='w+',shape=(image.height,image.width,5))
                for top in range(0,image.height,32):
                    bottom=min(top+32,image.height)
                    rgba=image.crop((0,top,image.width,bottom)).convert('RGBA')
                    rgb=rgba.convert('RGB')
                    cmyk=ImageCms.profileToProfile(rgb,input_profile,destination,outputMode='CMYK',renderingIntent=ImageCms.Intent.RELATIVE_COLORIMETRIC,flags=ImageCms.Flags.BLACKPOINTCOMPENSATION)
                    pixels[top:bottom,:,:4]=np.asarray(cmyk,dtype=np.uint8)
                    pixels[top:bottom,:,4]=np.asarray(rgba.getchannel('A'),dtype=np.uint8)
                    cmyk.close();rgb.close();rgba.close()
                pixels.flush()
                tifffile.imwrite(target,pixels,photometric='separated',planarconfig='contig',extrasamples='unassalpha',iccprofile=icc,resolution=(dpi[0],dpi[1]),resolutionunit='INCH',rowsperstrip=32,compression='deflate',metadata=None)
                del pixels
    except DtfError:
        raise
    except Exception as error:
        raise DtfError('Не удалось преобразовать ДТФ-холст в U.S. Web Coated (SWOP) v2. Проверьте профиль цвета и повторите сборку.') from error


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


def inspect_image(path, name):
    try:
        from print_bot.dtf_render import inspect_art
        info = inspect_art(path, name)
        if info['width'] * info['height'] > MAX_SOURCE_PIXELS:
            raise DtfError(f"{name}: физический размер слишком большой для ДТФ.")
        if min(info['width'], info['height']) > WIDTH - 2 * MARGIN:
            raise DtfError(f"{name}: ни одна сторона не помещается в рабочую ширину 55 см.")
        return Artwork(path, info['width'], info['height'])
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


def compose_dtf(files, target, preview, valid=lambda: True, progress=None):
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
                info=inspect_art(source,name)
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
