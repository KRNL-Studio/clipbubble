import os
import random
import sqlite3
import time
import unittest

from clipbubble import store
from clipbubble.store import DB, LONG, sha, trace


def scrub(db):
    """Until it works: one from an earlier test may be busy with the file."""
    until = time.time() + 10
    while not db.scrub():
        assert time.time() < until
        time.sleep(0.05)


class Search(unittest.TestCase):
    """Searching with traces finds exactly what searching without them does."""

    def setUp(self):
        self.db = DB()
        for table in ("clips", "forgotten", "traces"):
            self.db.c.execute(f"DELETE FROM {table}")

    def add(self, text, kind="text"):
        h = "t:" + sha(text)
        self.db.insert_if_missing(kind, text, "T", h, time.time() - random.random() * 1000)
        return h

    def found(self, query):
        return [c.hash for c in self.db.clips(query=query)]

    def test_the_same_results_with_and_without_traces(self):
        rnd = random.Random(5)
        letters = "abcdeABCDE  \n%_\\'\"éÉßж漢🙂"
        texts = ["".join(rnd.choice(letters) for _ in range(rnd.choice((3, 50, LONG - 1, LONG, LONG + 1, 40_000)))) for _ in range(60)]
        texts.append("a" * (1 << 15) + "Needle" + "b" * (1 << 15))  # Across the step the runs are read in.
        texts.append("before\0after " + "x" * LONG)
        for t in texts:
            self.add(t)
        queries = list("abE%_\\'é漢🙂q") + ["needle", "ANeedleB", "before", "after", "after x", "aé", "É", "xyzzy", "a%", "__"]
        for t in texts:
            for n in (1, 2, 3, 4, 5, 9):
                at = rnd.randrange(max(1, len(t) - n))
                queries += [t[at:at + n], t[-n:], t[:n].swapcase()]
        plain = {q: self.found(q) for q in queries}
        self.db.index_texts()
        self.assertGreater(self.db.c.execute("SELECT count(*) FROM traces").fetchone()[0], 5)
        for q in queries:
            self.assertEqual(self.found(q), plain[q], repr(q))

    def test_a_trace_rules_out_texts_without_the_words(self):
        rnd = random.Random(6)
        for i in range(20):
            self.add(" ".join(rnd.choice(("lorem", "ipsum", "dolor", "amet", str(i))) for _ in range(2000)))
        wanted = self.add("invoice " + "lorem ipsum " * 1000)
        self.db.index_texts()
        self.assertEqual(len(self.db._ruled_out("invoice")), 20)
        self.assertEqual(self.found("INVOICE"), [wanted])

    def test_a_text_without_a_trace_is_still_found(self):
        h = self.add("plain needle " + "x" * LONG)
        self.assertEqual(self.db.c.execute("SELECT count(*) FROM traces").fetchone()[0], 0)
        self.assertEqual(self.found("needle"), [h])

    def test_only_long_texts_get_one(self):
        self.add("x" * LONG)
        self.add("/tmp/a.png\n" * LONG, kind="file")
        self.db.index_texts()
        self.assertEqual(self.db.c.execute("SELECT count(*) FROM traces").fetchone()[0], 0)

    def test_a_trace_goes_with_its_text(self):
        for drop in (lambda h: self.db.delete(hash=h), lambda h: self.db.tombstone(store.Stamp(h, time.time() + 1, True)),
                     lambda _h: self.db.delete_all(), lambda h: self.db.received(h, text="another " + "y" * LONG),
                     lambda h: self.db.c.execute("DELETE FROM clips WHERE hash = ?", (h,))):
            h = self.add(f"secret {time.time()} " + "x" * LONG)
            self.db.index_texts()
            bits = self.db.c.execute("SELECT bits FROM traces").fetchone()[0]
            drop(h)
            self.assertEqual(self.db.c.execute("SELECT count(*) FROM traces").fetchone()[0], 0)
            scrub(self.db)
            for name in ("", "-wal"):
                path = str(store.DB_PATH) + name
                if os.path.exists(path):
                    with open(path, "rb") as f:
                        self.assertNotIn(bits[:512], f.read(), "nothing of it is left on disk")
            self.db.c.execute("DELETE FROM clips")

    def test_a_long_copy_is_traced_soon_after(self):
        self.db.upsert("text", "z" * LONG + "end", None, "T", "t:soon")
        until = time.time() + 10
        while time.time() < until and not self.db.c.execute("SELECT count(*) FROM traces").fetchone()[0]:
            time.sleep(0.05)
        self.assertEqual(self.db.c.execute("SELECT bits FROM traces").fetchone()[0], trace("z" * LONG + "end"))

    def test_a_listed_text_is_cut_but_whole_again_when_asked(self):
        text = "start " + "é" * store.HEAD * 2
        self.add(text)
        c = self.db.listed()[0]
        self.assertTrue(text.startswith(c.text) and store.HEAD < len(c.text) < len(text))
        self.assertEqual(self.db.whole(c).text, text)
        self.db.delete(hash=c.hash)
        self.assertIsNone(self.db.whole(c), "half a text is never pasted as if it were all of it")

    def test_a_long_list_of_files_isnt_cut(self):
        paths = "\n".join(f"/tmp/some folder/file {i}.txt" for i in range(2000))
        self.add(paths, kind="file")
        self.assertEqual(self.db.listed()[0].text, paths)


class Together(unittest.TestCase):
    def setUp(self):
        self.db = DB()
        for table in ("clips", "forgotten"):
            self.db.c.execute(f"DELETE FROM {table}")
        self.told, was = [], store.changed
        store.changed = self.told.append
        self.addCleanup(setattr, store, "changed", was)

    def test_listeners_hear_once_when_its_all_in(self):
        other = DB()
        with self.db.together():
            self.db.upsert("text", "a", None, "T", "t:a")
            with self.db.together():
                self.db.upsert("text", "b", None, "T", "t:b")
            self.db.delete(hash="t:a")
            self.assertEqual((self.told, other.exists("t:b")), ([], False))
        self.assertEqual((self.told, other.exists("t:b"), other.exists("t:a")), ([["t:a", "t:b", "t:a"]], True, False))

    def test_a_failure_leaves_nothing_behind(self):
        with self.assertRaises(ZeroDivisionError):
            with self.db.together():
                self.db.upsert("text", "a", None, "T", "t:a")
                1 / 0
        self.assertEqual((self.db.exists("t:a"), self.told, self.db.c.in_transaction), (False, [], False))
        self.db.upsert("text", "b", None, "T", "t:b")
        self.assertEqual(self.told, [["t:b"]], "later changes are heard of as usual")


class Upgrade(unittest.TestCase):
    """A history from an earlier version, opened by this one, and by the earlier one again afterwards."""

    # What 2.3.0 runs every time it opens the file.
    OLD_OPEN = """
        PRAGMA journal_mode=WAL;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS clips(
          id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
          file TEXT, source TEXT NOT NULL DEFAULT '', hash TEXT UNIQUE NOT NULL, created REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS clips_created ON clips(created);
        CREATE TABLE IF NOT EXISTS forgotten(hash TEXT PRIMARY KEY, at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT NOT NULL, os TEXT NOT NULL DEFAULT '');
    """
    COLUMNS = "id,kind,text,file,source,created,hash"

    def old(self, synced=True, version=2):
        for end in ("", "-wal", "-shm"):
            if os.path.exists(str(store.DB_PATH) + end):
                os.remove(str(store.DB_PATH) + end)
        store.IMAGES.mkdir(parents=True, exist_ok=True)
        c = sqlite3.connect(store.DB_PATH, isolation_level=None)
        c.executescript(self.OLD_OPEN)
        if synced:
            c.execute("ALTER TABLE clips ADD COLUMN origin TEXT NOT NULL DEFAULT ''")
            c.execute("ALTER TABLE clips ADD COLUMN remote INTEGER NOT NULL DEFAULT 0")
            c.execute(f"PRAGMA user_version = {version}")
        now = time.time()
        for i in range(200):
            c.execute("INSERT INTO clips(kind,text,file,source,hash,created) VALUES(?,?,?,?,?,?)",
                      ("text", f"clip {i} " + "word " * (i * 20), None, "T", f"t:{i}", now - i))
        c.execute("INSERT INTO forgotten VALUES('t:gone', ?)", (now,))
        c.execute("INSERT INTO devices VALUES('d', 'Desk', 'macOS')")
        return c

    def rows(self, c):
        return [c.execute(q).fetchall() for q in (f"SELECT {self.COLUMNS} FROM clips ORDER BY id", "SELECT * FROM forgotten",
                                                  "SELECT * FROM devices")]

    def test_nothing_is_lost(self):
        for synced, version in ((False, 0), (True, 1), (True, 2)):
            c = self.old(synced, version)
            before = self.rows(c)
            c.close()
            db = DB()
            db.index_texts()
            self.assertEqual(self.rows(db.c), before)
            self.assertEqual(len(db.clips(limit=1000)), 200)
            self.assertEqual([x.hash for x in db.clips(query="clip 199 ")], ["t:199"])
            self.assertEqual(db.c.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertIn(db.c.execute("PRAGMA user_version").fetchone()[0], (1, 2), "what earlier versions go by")
            scrub(db)
            self.assertEqual(self.rows(db.c), before)

    def test_an_earlier_version_can_use_it_afterwards(self):
        self.old().close()
        db = DB()
        db.index_texts()
        old = sqlite3.connect(store.DB_PATH, isolation_level=None)
        old.executescript(self.OLD_OPEN)
        self.assertGreaterEqual(old.execute("PRAGMA user_version").fetchone()[0], 1)
        # Its own insert, bump, search, delete and update of a synced text.
        old.execute("""INSERT INTO clips(kind,text,file,source,hash,created) VALUES(?,?,?,?,?,?)
                       ON CONFLICT(hash) DO UPDATE SET created=excluded.created""",
                    ("text", "from before " + "x" * 9000, None, "T", "t:old", time.time() + 1))
        old.execute("UPDATE clips SET created = ? WHERE hash = 't:150'", (time.time() + 2,))
        self.assertEqual(len(old.execute("SELECT id FROM clips WHERE text LIKE '%from before%'").fetchall()), 1)
        old.execute("DELETE FROM clips WHERE hash = 't:199'")
        old.execute("UPDATE clips SET text = 'changed' WHERE hash = 't:198'")
        self.assertEqual([c.hash for c in db.clips(query="from before")], ["t:old"])
        self.assertEqual([c.hash for c in db.clips(limit=2)], ["t:150", "t:old"])
        self.assertEqual([c.hash for c in db.clips(query="changed")], ["t:198"])
        orphans = db.c.execute("SELECT count(*) FROM traces WHERE id NOT IN (SELECT id FROM clips WHERE length(text) > 4096)")
        self.assertEqual(orphans.fetchone()[0], 0)
        old.execute("VACUUM")
        self.assertEqual(len(db.clips(limit=1000)), 200)
        self.assertEqual(db.c.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        old.close()

    def test_two_processes_can_open_an_older_history_at_once(self):
        import subprocess
        import sys
        opens = ("import sys, time; sys.stdin.readline()\n"
                 "from clipbubble.store import DB\nd = DB(); d.index_texts(); d.upsert('text', sys.argv[1], None, 'T', sys.argv[1])\n"
                 "print(len(d.clips(limit=1000)) >= 201)")
        for synced in (False, True):
            self.old(synced).close()
            started = [subprocess.Popen([sys.executable, "-c", opens, f"t:new{i}"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, text=True, cwd=os.path.dirname(os.path.dirname(__file__)),
                                        env=dict(os.environ, CLIPBUBBLE_HOME=str(store.DIR))) for i in range(6)]
            time.sleep(0.3)
            for p in started:
                p.stdin.write("\n")
                p.stdin.flush()
            self.assertEqual([p.communicate()[:2] for p in started], [("True\n", "")] * 6)
            db = DB()
            self.assertEqual(len(db.clips(limit=1000)), 206)
            self.assertEqual(db.c.execute("PRAGMA integrity_check").fetchone()[0], "ok")
