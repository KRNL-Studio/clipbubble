import os
import sqlite3
import threading
import time
import unittest

from clipbubble import store
from clipbubble.store import DB, Prefs, sha
from clipbubble.sync import Entry, Stamp


class Store(unittest.TestCase):
    def setUp(self):
        self.db = DB()
        self.db.c.execute("DELETE FROM clips")
        self.db.c.execute("DELETE FROM forgotten")

    def test_delete_leaves_tombstone(self):
        self.db.upsert("text", "x", None, "T", "t:" + sha("x"))
        self.db.delete(hash="t:" + sha("x"))
        st = self.db.stamp("t:" + sha("x"))
        self.assertTrue(st.deleted)
        old = time.time() - 60
        self.db.insert_if_missing("text", "x", "T", "t:" + sha("x"), old)
        self.assertFalse(self.db.exists("t:" + sha("x")), "a deleted item doesn't come back with an older time")

    def test_sync_insert_bump_tombstone(self):
        now = time.time()
        e = Entry("t:y", now - 5, "text", "y", "Safari", "dev-1")
        self.db.insert(e, "dev-1")
        c = self.db.clip(hash="t:y")
        self.assertEqual((c.origin, c.remote), ("dev-1", False))
        self.db.bump("t:y", now)
        self.assertAlmostEqual(self.db.stamp("t:y").time, now)
        self.db.tombstone(Stamp("t:y", now - 1, True))
        self.assertTrue(self.db.exists("t:y"), "an older delete loses to a newer copy")
        self.db.tombstone(Stamp("t:y", now + 1, True))
        self.assertFalse(self.db.exists("t:y"))

    def make_old(self):
        """Puts the database back to how versions before sync left it."""
        self.db.c.executescript("""
            BEGIN IMMEDIATE;
            DROP TABLE clips;
            CREATE TABLE clips(
              id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
              file TEXT, source TEXT NOT NULL DEFAULT '', hash TEXT UNIQUE NOT NULL, created REAL NOT NULL);
            INSERT INTO clips(kind, text, hash, created) VALUES('text', 'old', 't:old', 1);
            PRAGMA user_version = 0;
            COMMIT;
        """)

    def test_two_connections_can_update_an_older_database_at_once(self):
        for _ in range(40):
            self.make_old()
            errors, together = [], threading.Barrier(3)

            def opened():
                together.wait()
                try:
                    DB().c.close()
                except sqlite3.Error as e:
                    errors.append(str(e))

            threads = [threading.Thread(target=opened) for _ in range(3)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(errors, [], "every one opens")
            self.db.upsert("text", "after", None, "T", "t:after")
            self.assertTrue(self.db.exists("t:old"), "the old row is still there")

    def test_a_database_that_cant_be_updated_isnt_left_locked(self):
        self.make_old()
        # One of the two columns is there already, so adding it fails partway.
        self.db.c.execute("ALTER TABLE clips ADD COLUMN remote INTEGER NOT NULL DEFAULT 0")
        with self.assertRaises(sqlite3.Error) as failure:
            DB()
        self.db.c.execute("PRAGMA busy_timeout = 200")
        self.db.c.execute("DROP TABLE clips")
        self.assertIsNotNone(failure.exception)
        DB().c.close()

    @staticmethod
    def on_disk(text):
        """Whether any of the database's files still holds this text."""
        files = [p for p in store.DIR.iterdir() if p.name.startswith(store.DB_PATH.name)]
        return any(text.encode() in p.read_bytes() for p in files)

    def test_deleted_text_leaves_the_disk(self):
        secret = "vermilion otter 4471"
        self.db.upsert("text", secret, None, "T", "t:secret")
        self.assertTrue(self.on_disk(secret), "a copy is on the disk")
        self.db.delete(hash="t:secret")
        self.assertTrue(self.db.scrub())
        self.assertFalse(self.on_disk(secret), "a deleted copy isn't")

    def test_text_deleted_by_an_older_version_leaves_the_disk(self):
        secret = "cobalt heron 9026"
        self.db.c.execute("PRAGMA secure_delete=OFF")
        self.db.upsert("text", secret * 400, None, "T", "t:old secret")
        self.db.c.execute("DELETE FROM clips WHERE hash = 't:old secret'")
        self.db.c.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        self.assertTrue(self.on_disk(secret), "an older version left it behind")
        self.db.c.execute("PRAGMA user_version = 1")
        self.assertTrue(DB().scrub())
        self.assertFalse(self.on_disk(secret), "the first scrub rewrites the file")
        self.assertEqual(self.db.c.execute("PRAGMA user_version").fetchone()[0], 2, "and does it once")

    def test_a_delete_scrubs_by_itself(self):
        secret = "saffron lynx 3358"
        self.db.upsert("text", secret, None, "T", "t:by itself")
        self.db.delete(hash="t:by itself")
        deadline = time.time() + 10
        while self.on_disk(secret) and time.time() < deadline:
            time.sleep(0.05)
        self.assertFalse(self.on_disk(secret))

    def test_hidden_categories(self):
        self.assertTrue(self.db.allowed("text", "Safari"))
        Prefs.set("save.text", False)
        try:
            self.assertFalse(self.db.allowed("text", "Safari"))
            self.db.upsert("text", "z", None, "T", "t:z")
            self.assertNotIn("t:z", [s.hash for s in self.db.stamps()], "hidden items aren't offered to peers")
        finally:
            Prefs.set("save.text", True)

    def test_changed_hook(self):
        seen, hook = [], store.changed
        store.changed = seen.extend
        try:
            self.db.upsert("text", "w", None, "T", "t:w")
        finally:
            store.changed = hook
        self.assertEqual(seen, ["t:w"])

    def test_save_device_reports_news(self):
        self.assertTrue(self.db.save_device("dev-3", "ROG", "linux"), "a new device is news")
        self.assertFalse(self.db.save_device("dev-3", "ROG", "linux"), "the same device again isn't")
        self.assertTrue(self.db.save_device("dev-3", "ROG 2", "linux"), "a new name is news")
        self.assertIn(("dev-3", "ROG 2", "linux"), self.db.devices())

    def test_devices_filter_source(self):
        self.db.save_device("dev-2", "ROG", "linux")
        self.db.insert(Entry("t:r", time.time(), "text", "r", "Terminal", "dev-2"), "dev-2")
        self.assertEqual([c.hash for c in self.db.clips(source="rog")], ["t:r"])


class Sweep(unittest.TestCase):
    def test_prune_clears_old_leftovers_and_nothing_else(self):
        db = DB()
        incoming = store.DIR / "incoming"
        incoming.mkdir(exist_ok=True)
        store.IMAGES.mkdir(exist_ok=True)
        old = time.time() - 30 * 86400
        kept = store.IMAGES / "kept.png"
        db.upsert("image", "", str(kept), "Preview", "i:kept")
        self.addCleanup(db.delete, hash="i:kept")
        files = {"leftover": store.IMAGES / "leftover.png", "kept": kept, "recent": store.IMAGES / "recent.png", "partial": incoming / "partial-0"}
        for f in files.values():
            f.write_bytes(b"x")
            os.utime(f, (old, old))
        os.utime(files["recent"], None)
        db.prune()
        self.assertFalse(files["leftover"].exists(), "an old image with no row goes")
        self.assertFalse(files["partial"].exists(), "and an old partial download")
        self.assertTrue(files["kept"].exists(), "an image with a row stays")
        self.assertTrue(files["recent"].exists(), "and one too recent to judge")
        files["recent"].unlink()
        (incoming / "partial-0").write_bytes(b"x")
        db.delete_all()
        self.assertFalse(incoming.exists(), "Clear all takes partial downloads too")
