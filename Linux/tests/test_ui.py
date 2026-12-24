"""The panel's list, on a real display. Nothing here talks to the desktop or a ClipBubble already running on it."""
import time
import unittest

try:
    import gi
    gi.require_version("Gtk", "4.0")
    from gi.repository import GLib, Gtk
    from clipbubble import ui
    READY = Gtk.init_check()
except (ImportError, ValueError):
    READY = False

from clipbubble import pro, store
from clipbubble.store import DB, HEAD, sha


@unittest.skipUnless(READY, "needs GTK 4 and a display")
class Panel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        was = pro._shared
        cls.addClassCleanup(setattr, pro, "_shared", was)
        pro._shared = pro.Pro(forced=True).bootstrap()

        class NoDesktop:
            def __getattr__(self, name):
                return lambda *a, **k: None
        cls.app = app = ui.App()
        app.set_application_id(None)
        app.shell = NoDesktop()
        app.engine.start = lambda: None
        app.import_folders = app.sync_watchers = lambda: None
        app.register(None)
        app.activate()
        app.win.present()
        cls.db = app.db

    def settle(self, cond=lambda: False, seconds=0.3):
        ctx, end = GLib.MainContext.default(), time.time() + seconds
        while time.time() < end and not cond():
            ctx.iteration(False)
            time.sleep(0.001)
        return cond()

    def setUp(self):
        self.db.delete_all()
        self.db.c.execute("DELETE FROM forgotten")
        self.app.search.set_text("")
        self.app.selection = None

    def fill(self, n):
        now = time.time()
        with self.db.together():
            for i in range(n):
                self.db.insert_if_missing("text", f"clip {i:03}", "T", f"t:{i}", now - 10 - i)
        self.app.reload(fresh=True)

    def shown(self):
        """The titles on screen, in order, straight from the widgets."""
        out, row = [], self.app.listbox.get_first_child()
        while row:
            if row.get_visible():
                out.append(row.title.get_label())
            row = row.get_next_sibling()
        return out

    def test_rows_are_used_again(self):
        self.fill(100)
        rows = set(self.app.rows)
        for q in ("clip 05", "nothing like it", "clip", ""):
            self.app.selection = None
            self.app.set_query(q)
            self.assertEqual(self.shown(), [c.text for c in self.app.clips[:ui.PAGE]])
        self.assertEqual(set(self.app.rows), rows)

    def test_the_rest_shows_up_on_the_way_down(self):
        self.fill(100)
        self.assertEqual(len(self.shown()), ui.PAGE)
        for i in range(1, 100):
            self.app.move(1)
            self.assertEqual(self.app.selected().text, f"clip {i:03}")
        self.assertEqual(self.shown(), [f"clip {i:03}" for i in range(100)])
        self.app.reload()
        self.assertEqual((self.app.selected().text, len(self.shown())), ("clip 099", 100), "a refresh keeps the place")
        self.app.set_query("clip 0")
        self.assertEqual(self.app.scroll.get_vadjustment().get_value(), 0)

    def test_scrolling_makes_more(self):
        self.fill(100)
        a = self.app.scroll.get_vadjustment()
        for _ in range(20):
            self.settle(seconds=0.05)
            a.set_value(a.get_upper() - a.get_page_size())
        self.assertEqual(len(self.shown()), 100)

    def test_the_selection_is_what_the_row_shows_now(self):
        self.fill(40)
        self.assertEqual(self.app.selection, self.app.clips[0].id)
        self.app.set_query("clip 017")
        self.assertEqual((self.app.selected().text, self.app.selection), ("clip 017", self.app.clips[0].id))
        self.app.set_query("")
        self.assertEqual(self.app.selected().text, "clip 017", "clearing the search keeps it")
        self.app.set_query("nothing like it")
        self.assertIsNone(self.app.selected(), "a hidden row can't be picked")
        self.app.set_query("")
        self.assertEqual(self.app.selected().text, "clip 017")
        self.app.delete(self.app.selected())
        self.assertEqual(self.app.selected().text, "clip 018")

    def test_a_burst_shares_a_few_refreshes_and_counts_every_item(self):
        self.fill(5)
        self.settle()
        times, real = [], self.app.reload
        self.app.reload = lambda **k: times.append(1) or real(**k)
        self.addCleanup(self.app.__dict__.pop, "reload")
        self.app.win.set_visible(False)
        self.app.unseen = 0
        for _ in range(50):
            self.app.engine.on_received()
            self.app.engine.on_new()
        self.settle(seconds=0.5)
        self.assertEqual(self.app.unseen, 50)
        self.app.win.set_visible(True)
        for i in range(50):
            self.db.insert_if_missing("text", f"new {i}", "T", f"t:n{i}", time.time() - 5 + i / 100)
            self.app.engine.on_received()
            self.app.engine.on_new()
        self.settle(seconds=0.5)
        self.assertLessEqual(len(times), 4)
        self.assertEqual(self.shown()[0], "new 49", "the last one is there at the end")

    def test_a_long_text_is_picked_in_full(self):
        text = "long " + "y" * HEAD * 2
        self.db.upsert("text", text, None, "T", "t:" + sha(text))
        self.app.reload()
        wrote, real = [], ui.board.write
        ui.board.write = lambda _s, c: wrote.append(c.text) or True
        self.addCleanup(setattr, ui.board, "write", real)
        self.app.pick(self.app.selected(), False)
        self.assertEqual(wrote, [text])
        self.assertEqual(self.db.whole(self.db.listed()[0]).text, text, "and stays whole in history")
        self.app.win.set_visible(True)

    def test_pictures_come_in_after_the_list(self):
        from gi.repository import GdkPixbuf
        blank = GdkPixbuf.Pixbuf.new(GdkPixbuf.Colorspace.RGB, False, 8, 40, 30)
        blank.fill(0x336699FF)
        path = str(store.IMAGES / "test-row.png")
        blank.savev(path, "png", [], [])
        self.db.upsert("image", "", path, "T", "i:row")
        self.app.reload(fresh=True)
        row = self.app.rows[0]
        self.assertTrue(row.frame.get_visible() and not row.picture.get_visible())
        self.assertTrue(self.settle(row.picture.get_visible, 5))
        self.assertFalse(row.frame.get_visible())
        self.app.reload()
        self.assertTrue(self.app.rows[0].picture.get_visible(), "at once from then on")
        self.fill(3)
        self.assertEqual([r.picture.get_visible() for r in self.app.rows if r.clip.kind == "text"], [False] * 3)
