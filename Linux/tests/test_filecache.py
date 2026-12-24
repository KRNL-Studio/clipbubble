import json
import os
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

from clipbubble import filecache
from clipbubble.store import DIR, Prefs


class Files(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)

    def save(self, path, text):
        tmp = path.with_suffix(".tmp")
        tmp.write_text(text)
        os.replace(tmp, path)

    def test_a_file_is_read_again_only_once_it_changed(self):
        path, reads = self.folder / "a.json", []

        def read(p):
            reads.append(p)
            return Path(p).read_text() if os.path.exists(p) else None
        held = filecache.Cached(read)
        self.assertEqual((held.get(path), held.get(path), len(reads)), (None, None, 1))
        for i, text in enumerate(("one", "two", "six")):  # The same length, and maybe within one tick of the clock.
            self.save(path, text)
            self.assertEqual((held.get(path), held.get(path), len(reads)), (text, text, i + 2))
        path.unlink()
        self.assertIsNone(held.get(path))

    def test_settings_saved_by_another_process_are_noticed(self):
        self.assertIsNone(Prefs.get("from-elsewhere"))
        self.save(DIR / "prefs.json", json.dumps(dict(Prefs.load(), **{"from-elsewhere": 1})))
        self.assertEqual(Prefs.get("from-elsewhere"), 1)
        Prefs.load()["from-elsewhere"] = 2
        self.assertEqual(Prefs.get("from-elsewhere"), 1, "a copy is the caller's to change")
        Prefs.set("from-elsewhere", None)

    @unittest.skipUnless(sys.platform == "linux", "inotify")
    def test_a_change_ends_the_wait(self):
        changes = filecache.Changes([self.folder])
        self.addCleanup(changes.close)
        self.assertIsNotNone(changes.fd)
        started = time.monotonic()
        self.assertFalse(changes.wait(0.2))
        self.assertGreaterEqual(time.monotonic() - started, 0.19)
        threading.Timer(0.1, lambda: self.save(self.folder / "x", "1")).start()
        started = time.monotonic()
        self.assertTrue(changes.wait(10))
        self.assertLess(time.monotonic() - started, 5)
        time.sleep(0.2)
        changes.seen()
        self.assertFalse(changes.seen())

    def test_without_inotify_it_looks_every_second(self):
        changes = filecache.Changes([self.folder / "missing"])
        self.addCleanup(changes.close)
        self.assertIsNone(changes.fd)
        started = time.monotonic()
        self.assertTrue(changes.wait(60))
        self.assertLess(time.monotonic() - started, 5)
