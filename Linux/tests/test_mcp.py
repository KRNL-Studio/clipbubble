"""What agents get from clipbubble --mcp."""
import base64
import struct
import unittest
import zlib

from clipbubble import engine as eng
from clipbubble import mcp, store


class Agents(unittest.TestCase):
    def test_the_version_is_the_apps(self):
        self.assertEqual(mcp.version(), eng.VERSION)

    def test_an_image_goes_out_as_it_is_unless_its_too_big(self):
        def png(w, h):
            def part(kind, data):
                return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
            return (b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 0, 0, 0, 0)) +
                    part(b"IDAT", zlib.compress(bytes((w + 1) * h))) + part(b"IEND", b""))
        store.IMAGES.mkdir(parents=True, exist_ok=True)
        path = str(store.IMAGES / "agent.png")
        for size, same in (((1568, 10), True), ((10, 1568), True), ((3000, 1000), False)):
            with open(path, "wb") as f:
                f.write(png(*size))
            out = base64.b64decode(mcp.image_base64(path))
            if same:
                self.assertEqual(out, png(*size))
            else:
                try:
                    from gi.repository import GdkPixbuf  # noqa: F401
                except ImportError:
                    continue
                w, h = struct.unpack(">II", out[16:24])
                self.assertTrue(1560 < w <= 1568 and h == 522, (w, h))
        self.assertIsNone(mcp.image_base64(str(store.IMAGES / "missing.png")))
