import os
import io
import tempfile
import unittest
from pathlib import Path

import tifffile
from PIL import Image, ImageCms

from print_dtf import convert_dtf_canvas_to_swop


@unittest.skipUnless(os.getenv('USWEBCOATEDSWOP_ICC'), 'SWOP ICC profile is provided by the worker workflow')
class TestDtfSwopConversion(unittest.TestCase):
    def test_output_is_cmyk_tiff_with_embedded_profile_and_alpha(self):
        with tempfile.TemporaryDirectory() as work:
            source, target = Path(work) / 'source.png', Path(work) / 'partner.tif'
            image = Image.new('RGBA', (4, 4), (255, 0, 0, 0))
            image.putpixel((1, 1), (255, 0, 0, 255))
            image.save(source, dpi=(300, 300))
            convert_dtf_canvas_to_swop(source, target)
            with tifffile.TiffFile(target) as result:
                page = result.pages[0]
                self.assertEqual(page.photometric.name, 'SEPARATED')
                self.assertEqual(page.extrasamples[0].name, 'UNASSALPHA')
                profile = ImageCms.ImageCmsProfile(io.BytesIO(bytes(page.tags['InterColorProfile'].value)))
                self.assertEqual(profile.profile.profile_description, 'U.S. Web Coated (SWOP) v2')
                pixels = page.asarray()
                self.assertEqual(int(pixels[0, 0, 4]), 0)
                self.assertEqual(int(pixels[1, 1, 4]), 255)
                self.assertEqual(tuple(pixels.shape), (4, 4, 5))


if __name__ == '__main__':
    unittest.main()
