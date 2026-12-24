"""The engine writing what arrives in batches, and sending a long history without holding it all in memory."""
import threading
import time
import unittest

from clipbubble import engine as eng
from clipbubble import store, sync
from clipbubble.store import DB, sha
from clipbubble.sync import Entry, Hello, Stamp

from .test_boundary import RawPeer


def wait_for(cond, seconds=8):
    end = time.time() + seconds
    while time.time() < end and not cond():
        time.sleep(0.01)
    return cond()


class Batches(unittest.TestCase):
    def setUp(self):
        self.db = DB()
        self.db.delete_all()
        self.db.c.execute("DELETE FROM forgotten")
        self.e = eng.Engine()
        self.told = []
        self.e.on_received = lambda: self.told.append("received")
        self.e.on_new = lambda: self.told.append("new")
        self.applied = []
        # As the app does: from another connection, which sees only what's in.
        self.e.apply = lambda c: self.applied.append((c.hash, self.db.exists(c.hash)))
        self.peer = RawPeer(self.e)
        self.addCleanup(self.peer.close)

    def entry(self, i, at=None, text=None):
        text = text or f"item {i}"
        return Entry("t:" + sha(text), at or time.time() - 1000 + i, "text", text, "Terminal", "other")

    def together(self, frames):
        """Has the engine handle these as if they came in one read."""
        done = threading.Event()
        self.e.post(lambda: (self.e.handle_all(frames, self.peer.session), done.set()))
        self.assertTrue(done.wait(10))

    def test_a_run_of_items_is_written_once_and_refreshes_once(self):
        writes, was = [], store.changed
        store.changed = lambda hashes: writes.append(len(hashes))
        self.addCleanup(setattr, store, "changed", was)
        entries = [self.entry(i) for i in range(100)]
        self.together([(sync.PUT, e) for e in entries] + [(sync.TOMBSTONE, Stamp(entries[0].hash, time.time(), True))])
        self.assertEqual(writes, [101], "one transaction")
        self.assertEqual((self.told.count("received"), self.told.count("new")), (1, 100), "each is news, but one refresh shows them all")
        self.assertEqual(len(self.db.clips()), 99)
        self.assertEqual(self.db.clips()[0].hash, entries[-1].hash)

    def test_the_newest_reaches_the_clipboard_once_its_in(self):
        now = time.time()
        entries = [self.entry(0), self.entry(1, now - 0.2), self.entry(2, now - 0.1)]
        self.together([(sync.PUT, e) for e in entries])
        self.assertEqual(self.applied, [(entries[1].hash, True), (entries[2].hash, True)])
        self.assertIsNotNone(self.peer.first(lambda f: f == (sync.APPLIED, entries[2].hash)))

    def test_a_bad_frame_doesnt_take_the_others_with_it(self):
        entries = [self.entry(i) for i in range(6)]
        real = self.e.received

        def received(e, s):
            if e.hash == entries[2].hash:
                raise OSError("no space left")
            real(e, s)
        self.e.received = received
        self.together([(sync.PUT, e) for e in entries[:4]])
        self.together([(sync.PUT, entries[4])])
        self.together([(sync.PING, 5.0), (sync.PUT, entries[2]), (sync.PING, 6.0), (sync.PUT, entries[5])])
        self.assertEqual({c.hash for c in self.db.clips()}, {e.hash for i, e in enumerate(entries) if i != 2})
        self.assertIsNotNone(self.peer.first(lambda f: f == (sync.PONG, 6.0)))

    def test_order_inside_a_run_is_kept(self):
        a, at = self.entry(1), time.time()
        again = a._replace(time=at - 5)
        self.together([(sync.PUT, a), (sync.TOMBSTONE, Stamp(a.hash, at - 10, True)), (sync.PUT, again)])
        self.assertEqual(self.db.stamp(a.hash), again.stamp)
        self.together([(sync.PUT, again._replace(time=at - 4)), (sync.TOMBSTONE, Stamp(a.hash, at - 3, True)), (sync.PUT, again)])
        self.assertEqual(self.db.stamp(a.hash), Stamp(a.hash, at - 3, True))


class FirstSync(unittest.TestCase):
    def test_a_long_history_waits_for_the_link_and_a_new_copy_doesnt_wait_behind_it(self):
        db = DB()
        db.delete_all()
        size = 500_000
        for i in range(60):
            text = f"old {i} " + "x" * size
            db.insert_if_missing("text", text, "T", "t:" + sha(text), time.time() - 1000 + i)
        self.addCleanup(db.delete_all)
        e = eng.Engine()

        class Slow(RawPeer):
            go = threading.Event()

            def _read(self):
                self.go.wait()
                super()._read()

            def first(self, match, seconds=8):
                return super().first(match, seconds) if self.go.is_set() else None

        peer = Slow(e)
        self.addCleanup(peer.close)
        self.assertTrue(wait_for(lambda: peer.session.owed and peer.session.waiting >= eng.OWED_AHEAD))
        time.sleep(0.2)
        self.assertLess(peer.session.waiting, eng.OWED_AHEAD + 2 * size, "no more than a few MB is ready at a time")
        store.changed = lambda hashes: e.post(lambda: e.broadcast(hashes))
        self.addCleanup(setattr, store, "changed", None)
        db.upsert("text", "just copied", None, "T", "t:now")
        done = threading.Event()
        e.post(done.set)
        done.wait(5)
        peer.go.set()
        self.assertTrue(wait_for(lambda: sum(f[0] == sync.PUT for f in peer.frames) == 61, 20))
        order = [f[1].hash for f in peer.frames if f[0] == sync.PUT]
        self.assertEqual(len(set(order)), 61, "everything once")
        self.assertLess(order.index("t:now"), 30)
        self.assertEqual(peer.session.waiting, 0)
