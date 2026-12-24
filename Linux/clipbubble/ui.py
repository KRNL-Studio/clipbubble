"""The Linux app: the bubble and peek (drawn by the shell extension), and the panel and settings (GTK 4)."""
import os
import queue
import subprocess
import threading
import time
from pathlib import Path
from urllib.parse import quote

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango  # noqa: E402

from . import board, mascots, pairing, peers, pro, qr  # noqa: E402
from .capture import Capture  # noqa: E402
from .engine import Engine, log, ssh_hosts, state_text  # noqa: E402
from .shell import NAME as SHELL_NAME, Shell  # noqa: E402
from .store import DB, Prefs, is_image_path, sha  # noqa: E402

TITLE = "ClipBubble"
FILTERS = [("all", "All"), ("text", "Text"), ("image", "Images"), ("file", "Files"), ("shots", "Screenshots"),
           ("downloads", "Downloads")]
TERMINALS = ("terminal", "ptyxis", "kitty", "alacritty", "foot", "wezterm", "konsole", "xterm", "tilix", "terminator",
             "ghostty", "console", "rio", "warp")
TEMP_EXTS = {"crdownload", "download", "part", "partial", "tmp", "opdownload"}
HOTKEY = "<Control><Alt>v"
PAGE = 30  # rows made at a time: the panel shows nine, and making all 300 is what used to hold up every letter typed
REFRESH_EVERY = 0.2  # seconds between refreshes while items pour in from another machine

CSS = """
window.cb { background: transparent; }
.panel { font-family: "Geist", "Inter", sans-serif; background: #181816; border-radius: 16px; border: 1px solid #494942; color: #f5f4ed; }
.panel entry.search, .panel entry.search:focus-within { background: none; border: none; box-shadow: none; outline: none; color: #f5f4ed; font-size: 16px; min-height: 40px; padding: 0 6px; }
.chip { background: none; border: none; box-shadow: none; padding: 6px 9px; border-radius: 8px 8px 0 0; font-size: 12px;
        font-weight: 600; color: #bbb9af; min-height: 17px; }
.chip:checked { background: #f5f4ed; color: #161614; }
.chip:hover:not(:checked) { background: #343431; }
.sep { background: #343431; min-height: 1px; }
.sheet, list.clips, .preview, .preview > viewport { background: #f5f4ed; color: #161614; }
.sheet { padding: 7px 0; border-radius: 11px; }
list.clips row { border-radius: 8px; color: #161614; padding: 0 9px; min-height: 34px; margin: 0 4px; }
list.clips row:hover:not(:selected) { background: #e4e2da; }
list.clips row:selected { color: #f5f4ed; background: #161614; }
.title { font-size: 13px; font-weight: 500; }
.sub, .dim { font-size: 12px; color: #bbb9af; }
.sheet .sub, .sheet .dim { font-size: 11px; color: #66665e; }
.sheet row:selected .sub, .sheet row:selected .dim { color: #bbb9af; }
.key, .section, .mono { font-family: "Geist Mono", monospace; }
.key { font-size: 11px; color: #f5f4ed; background: #343431; border-radius: 4px; padding: 2px 5px; }
.tile { border-radius: 7px; background: #e4e2da; color: #161614; }
row:selected .tile { background: #343431; color: #f5f4ed; }
.mono { font-size: 12px; }
.section { font-size: 11px; font-weight: 500; letter-spacing: 1px; color: #bbb9af; margin-top: 14px; }
.flat { background: none; border: none; box-shadow: none; }
.get { color: #f5f4ed; background: #161614; border-radius: 7px; font-size: 12px; font-weight: 600; padding: 5px 9px; min-height: 0; }
row:selected .get { color: #161614; background: #f5f4ed; }
progressbar trough { min-height: 4px; } progressbar progress { min-height: 4px; background: #ed5017; }
.artwork { border-radius: 11px; background: #181816; border: 1px solid #494942; padding: 4px; min-width: 0; min-height: 0; }
.artwork.on { border: 2px solid #ed5017; }
.emoji { font-size: 21px; }
.locked { background: rgba(255,255,255,0.05); border: 1px solid rgba(255,255,255,0.08); border-radius: 9px;
          margin: 4px 6px 6px 6px; padding: 8px; }
.locked:hover { background: rgba(255,255,255,0.1); }
.lock-tile { color: #bbb9af; min-width: 22px; min-height: 22px; }
.unlock, .pro-badge { background: #f5f4ed; color: #161614; border-radius: 6px; font-size: 11px; font-weight: 600; padding: 3px 8px; }
.pro-hero { background: #f5f4ed; border-radius: 11px; padding: 14px; }
.pro-hero label { color: #161614; }
.pro-title { font-size: 21px; font-weight: 600; }
.pro-headline { font-size: 13px; font-weight: 500; }
.pro-hero .pro-badge { color: #f5f4ed; background: #161614; }
.pro-feature { padding: 5px 0; }
.pro-icon { border-radius: 7px; min-width: 28px; min-height: 28px; color: #161614; background: #e4e2da; }
button.pro-buy { background: #f5f4ed; color: #161614; font-weight: 600; font-size: 14px; border-radius: 8px; padding: 8px; border: none; box-shadow: none; }
button.pro-buy:hover { background: #e4e2da; }
"""


def ago(t):
    s = int(time.time() - t)
    return "now" if s < 60 else f"{s // 60}m" if s < 3600 else f"{s // 3600}h" if s < 86400 else f"{s // 86400}d"


def human(n):
    for unit in ("bytes", "KB", "MB", "GB"):
        if n < 1000 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "bytes" else f"{n:.1f} {unit}"
        n /= 1000


def is_url(s):
    t = s.strip()
    return t.startswith(("http://", "https://")) and not any(c.isspace() for c in t)


def screenshot_folder():
    try:
        pics = subprocess.run(["xdg-user-dir", "PICTURES"], capture_output=True, text=True, timeout=2).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pics = ""
    custom = Prefs.get("screenshotFolder")
    if not pics or pics == str(Path.home()):
        pics = str(Path.home() / "Pictures")
    return Path(custom) if custom else Path(pics) / "Screenshots"


def downloads_folder():
    from .engine import downloads_dir
    return downloads_dir()


_thumbs = {}


def qr_texture(text, px=4):
    """A QR code as an image: black on white with the quiet zone, `px` pixels a module."""
    m = qr.encode(text)
    n = len(m) + 8
    def row(y):
        return bytes(c for x in range(n) for c in (0 if 4 <= y < n - 4 and 4 <= x < n - 4 and m[y - 4][x - 4] else 255,) * 3 * px)
    data = b"".join(row(y) * px for y in range(n))
    pixbuf = GdkPixbuf.Pixbuf.new_from_bytes(GLib.Bytes.new(data), GdkPixbuf.Colorspace.RGB, False, 8, n * px, n * px, n * px * 3)
    return Gdk.Texture.new_for_pixbuf(pixbuf)


_loads = queue.SimpleQueue()
_loading = {}


def thumb(path, px, ready):
    """A small copy of a picture, or None when there isn't one yet. Then `ready(texture)` gets it on the main thread:
    opening a screenshot takes a tenth of a second, and a list can hold dozens."""
    key = (path, px)
    if key in _thumbs:
        return _thumbs[key]
    if key in _loading:
        _loading[key].append(ready)
        return None
    if not _loading and not any(t.name == "clipbubble-thumbs" for t in threading.enumerate()):
        threading.Thread(target=_load_thumbs, daemon=True, name="clipbubble-thumbs").start()
    _loading[key] = [ready]
    _loads.put(key)
    return None


def _load_thumbs():
    while True:
        key = _loads.get()
        try:
            pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_scale(key[0], key[1], key[1], True)
        except GLib.Error:
            pixbuf = None
        GLib.idle_add(_thumb_loaded, key, pixbuf)


def _thumb_loaded(key, pixbuf):
    texture = _thumbs[key] = Gdk.Texture.new_for_pixbuf(pixbuf) if pixbuf else None
    if len(_thumbs) > 300:
        _thumbs.pop(next(iter(_thumbs)))
    for ready in _loading.pop(key, ()):
        ready(texture)
    return False


class Watcher:
    """New files in one folder, handed to on_new(path, mtime)."""

    def __init__(self, folder, include, on_new, max_age=None):
        self.folder, self.include, self.on_new, self.max_age = Path(folder), include, on_new, max_age
        self.folder.mkdir(parents=True, exist_ok=True)
        self.monitor, self.poll = None, 0
        try:
            self.monitor = Gio.File.new_for_path(str(self.folder)).monitor_directory(Gio.FileMonitorFlags.WATCH_MOVES, None)
            self.monitor.connect("changed", self.changed)
        except GLib.Error:
            # Out of inotify instances (a busy desktop hits the limit of 128): look every few seconds instead.
            log(f"polling {self.folder}")
            self.seen = time.time()
            self.poll = GLib.timeout_add_seconds(3, self.scan)

    def scan(self):
        newest = self.seen
        try:
            for e in os.scandir(self.folder):
                t = e.stat().st_mtime
                # A second's grace so a file still being written is picked up once it's done.
                if self.seen < t <= time.time() - 1 and self.include(e.path):
                    self.on_new(e.path, t)
                    newest = max(newest, t)
        except OSError:
            pass
        self.seen = newest
        return True

    def changed(self, _m, f, other, event):
        if event in (Gio.FileMonitorEvent.MOVED_IN, Gio.FileMonitorEvent.RENAMED):
            f = other if event == Gio.FileMonitorEvent.RENAMED else f
        elif event != Gio.FileMonitorEvent.CHANGES_DONE_HINT:
            return
        p = f.get_path() if f else None
        if not p or not self.include(p):
            return
        try:
            st = os.stat(p)
        except OSError:
            return
        if self.max_age and time.time() - st.st_mtime > self.max_age:
            return
        self.on_new(p, st.st_mtime)

    def existing(self, days=7):
        cutoff = time.time() - days * 86400
        out = []
        try:
            for e in os.scandir(self.folder):
                if self.include(e.path) and e.stat().st_mtime >= cutoff:
                    out.append((e.path, e.stat().st_mtime))
        except OSError:
            pass
        return out

    def stop(self):
        if self.monitor:
            self.monitor.cancel()
        if self.poll:
            GLib.source_remove(self.poll)


class App(Gtk.Application):
    def __init__(self):
        super().__init__(application_id="studio.krnl.ClipBubble.App", flags=Gio.ApplicationFlags.DEFAULT_FLAGS)
        self.db = DB()
        self.shell = Shell()
        self.engine = Engine()
        self.clips, self.selection, self.query, self.filter = [], None, "", "all"
        self.unseen = 0
        self.refresh_due, self.refreshed_at, self.news = 0, 0, False
        self.transfers = {}
        self.previewing = False
        self.shown_at = 0
        self.menu = None
        self.watchers = {}
        self.last_image_capture = 0
        self.last_screenshot = 0

    # Startup

    def do_activate(self):
        if getattr(self, "win", None):
            return
        self.hold()
        provider = Gtk.CssProvider()
        provider.load_from_string(CSS)
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        Gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", True)
        self.build_panel()

        self.capture = Capture(self.shell, on_change=self.captured_from_board)
        self.engine.apply = self.apply_synced
        self.engine.on_received = lambda: GLib.idle_add(self.refresh_soon)
        self.engine.on_new = lambda: GLib.idle_add(self.captured)
        self.engine.on_status = lambda: GLib.idle_add(self.statuses_changed)
        self.engine.on_transfers = lambda t: GLib.idle_add(self.transfers_changed, t)
        self.engine.start()
        # Pro turning on or off changes how far back the lists reach; a refused link offers Pro.
        pro.shared().on_change.append(lambda: GLib.idle_add(self.pro_changed))
        from . import direct
        direct.on_limit = lambda _name: GLib.idle_add(self.show_upgrade, "devices")
        self.shell.subscribe(HotKey=lambda _a: self.toggle(), BubbleClicked=self.toggle,
                             BubbleMoved=lambda c: Prefs.set("corner", c), PeekPicked=self.peek_picked)
        # The extension comes and goes with the shell (log out and in): give it the bubble each time it appears.
        Gio.bus_watch_name(Gio.BusType.SESSION, SHELL_NAME, Gio.BusNameWatcherFlags.NONE,
                           lambda *_: self.shell_appeared(), None)
        self.sync_watchers()
        self.import_folders()
        # Agents change the mascot from their own process (clipbubble --mcp).
        self.mascot_monitors = []
        try:
            for path in (mascots.SETTINGS, mascots.FOLDER):
                m = Gio.File.new_for_path(str(path)).monitor(Gio.FileMonitorFlags.NONE, None)
                m.connect("changed", lambda *_: GLib.timeout_add(150, self.mascot_changed))
                self.mascot_monitors.append(m)
        except GLib.Error:
            self.mascot_stamp = self.mascot_files()
            GLib.timeout_add_seconds(2, self.poll_mascot)
        GLib.timeout_add_seconds(3600, self.hourly)

    def shell_appeared(self):
        self.shell.set_hotkey(HOTKEY)
        self.push_bubble()
        self.push_peek()

    def hourly(self):
        self.db.prune()
        self.import_folders()
        return True

    # Bubble and peek

    def push_bubble(self):
        full_tile = False
        try:
            mascot = mascots.active()
            frames = mascots.frames(mascot)
            full_tile = mascot.get("kind") in ("mark", "blob")
        except Exception as e:
            log(f"mascot: {e!r}")
            frames = {}
        self.shell.set_bubble({"visible": True, "frames": frames, "badge": self.unseen, "fullTile": full_tile,
                               "paused": bool(Prefs.get("sync.paused")) and bool(Prefs.get("sync.hosts")),
                               "corner": Prefs.get("corner", "br"), "panelOpen": self.win.get_visible()})

    def mascot_files(self):
        out = []
        for p in (mascots.SETTINGS, mascots.FOLDER):
            try:
                out.append(os.stat(p).st_mtime)
            except OSError:
                out.append(0)
        return out

    def poll_mascot(self):
        now = self.mascot_files()
        if now != self.mascot_stamp:
            self.mascot_stamp = now
            self.mascot_changed()
        return True

    def mascot_changed(self):
        self.push_bubble()
        self.shell.pulse()
        if self.stack.get_visible_child_name() == "settings":
            self.fill_pets()
        return False

    def peek_row(self, c):
        icon = c.image_path if c.image_path and not c.remote and os.path.exists(c.image_path) else None
        symbol = "web-browser-symbolic" if is_url(c.text) else {
            "file": "text-x-generic-symbolic", "image": "image-x-generic-symbolic"
        }.get(c.kind, "format-justify-left-symbolic")
        return {"title": self.title_of(c), "subtitle": ago(c.created), "icon": icon, "symbol": symbol}

    def push_peek(self):
        self.recent = self.db.listed(limit=3, since_hours=pro.since_hours())
        self.shell.set_peek([self.peek_row(c) for c in self.recent], "Ctrl+Alt+V for all")

    def peek_picked(self, i, copy_only):
        if 0 <= i < len(getattr(self, "recent", [])):
            self.pick(self.recent[i], not copy_only)

    def captured_from_board(self):
        """A copy made on this machine. A screenshot's own clipboard copy is already in history as its file."""
        newest = self.db.newest()
        if newest and newest[1] == "image":
            self.last_image_capture = time.time()
            if time.time() - self.last_screenshot < 5:
                self.db.delete(hash=newest[0])
        self.captured()

    def refresh_soon(self):
        """History changed. Right away for one change; a run of them, as when a machine links, shares a few refreshes."""
        if not self.refresh_due:
            wait = self.refreshed_at + REFRESH_EVERY - time.monotonic()
            if wait <= 0:
                self.refresh_lists()
            else:
                self.refresh_due = GLib.timeout_add(int(wait * 1000) + 1, self.refresh_lists)
        return False

    def refresh_lists(self):
        self.refresh_due = 0
        self.push_peek()
        if self.win.get_visible():
            self.reload()
        if self.news:
            self.news = False
            self.push_bubble()
            self.shell.pulse()
        self.refreshed_at = time.monotonic()
        return False

    def captured(self):
        """Something new to announce, besides the lists."""
        if not self.win.get_visible():
            self.unseen += 1
        self.news = True
        return self.refresh_soon()

    # Synced items

    def apply_synced(self, c):
        """Engine thread: a copy from another machine goes on this clipboard."""
        if not board.write(self.shell, c):
            log(f"couldn't put {c.hash[:10]} on the clipboard")

    def statuses_changed(self):
        if self.stack.get_visible_child_name() == "settings":
            self.refresh_hosts()
        return False

    def transfers_changed(self, t):
        before, self.transfers = self.transfers, t
        if self.win.get_visible():
            if any(h not in t for h in before):
                self.reload()
            else:
                for row in self.rows:
                    if row.clip.hash in t:
                        row.update_transfer(t[row.clip.hash])
        return False

    # Folders

    def sync_watchers(self):
        def want(key, make):
            if Prefs.on(key) and key not in self.watchers:
                try:
                    self.watchers[key] = make()
                except (OSError, GLib.Error) as e:
                    log(f"can't watch {key}: {e!r}")
            elif not Prefs.on(key) and key in self.watchers:
                self.watchers.pop(key).stop()

        def shot(p):
            return is_image_path(p) or p.lower().endswith((".mp4", ".webm", ".mkv"))

        def on_shot(p, t):
            self.last_screenshot = time.time()
            self.db.insert_if_missing("file", p, "Screenshot", "f:" + sha(p), t)
            # GNOME already put the screenshot on the clipboard; keep only the file in history.
            newest = self.db.listed(limit=2)
            for c in newest:
                if c.kind == "image" and time.time() - self.last_image_capture < 5 and board.same_picture(c.file, p):
                    self.db.delete(hash=c.hash)
            self.captured()

        def download(p):
            name = os.path.basename(p)
            return name != "ClipBubble" and not name.startswith(".") and name.rsplit(".", 1)[-1].lower() not in TEMP_EXTS

        def on_download(p, t):
            self.db.insert_if_missing("file", p, "Downloads", "f:" + sha(p), t)
            self.captured()

        want("screenshots", lambda: Watcher(screenshot_folder(), shot, on_shot, max_age=120))
        want("downloads", lambda: Watcher(downloads_folder(), download, on_download))

    def import_folders(self):
        found = [(source, p, t) for source, key in (("Screenshot", "screenshots"), ("Downloads", "downloads"))
                 if key in self.watchers for p, t in self.watchers[key].existing()]
        with self.db.together():
            for source, p, t in found:
                self.db.insert_if_missing("file", p, source, "f:" + sha(p), t)
        self.push_peek()

    # Picking

    def pick(self, c, paste):
        if c.remote:
            self.engine.get(c.hash)
            return
        c = self.db.whole(c)
        ok = c and board.write(self.shell, c)
        self.hide_panel()
        if not ok:
            Gdk.Display.get_default().beep()
            return
        # Ours on the clipboard means capture skips it, so move it to the top here.
        self.db.upsert(c.kind, c.text, c.file, c.source, c.hash)
        self.push_peek()
        if paste and Prefs.get("autoPaste", True):
            GLib.timeout_add(160, self.paste)

    def paste(self):
        w = self.shell.focused()
        name = (w.get("app", "") + " " + w.get("wmClass", "")).lower()
        self.shell.paste(any(t in name for t in TERMINALS))
        return False

    # Panel

    def build_panel(self):
        self.win = Gtk.Window(application=self, title=TITLE, decorated=False, resizable=False)
        self.win.add_css_class("cb")
        self.win.set_default_size(400, 410)
        self.win.set_hide_on_close(True)
        self.win.connect("notify::is-active", self.focus_changed)
        keys = Gtk.EventControllerKey()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.key)
        self.win.add_controller(keys)

        self.stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE, transition_duration=80)
        self.stack.add_css_class("panel")
        self.stack.add_named(self.build_main(), "main")
        self.stack.add_named(self.build_settings(), "settings")
        self.stack.add_named(self.build_upgrade(), "pro")
        self.win.set_child(self.stack)

    def build_main(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        top = Gtk.Box(spacing=6, margin_start=14, margin_end=10)
        mark = Gtk.Image.new_from_file(str(mascots.MARK))
        mark.set_pixel_size(21)
        top.append(mark)
        self.search = Gtk.Entry(placeholder_text="Search clipboard…", hexpand=True)
        self.search.add_css_class("search")
        self.search.connect("changed", lambda e: self.set_query(e.get_text()))
        top.append(self.search)
        box.append(top)

        chips = Gtk.Box(spacing=2, margin_start=19, margin_end=18, margin_bottom=0)
        self.chips = {}
        group = None
        for tag, title in FILTERS:
            b = Gtk.ToggleButton(label=title)
            if group:
                b.set_group(group)
            group = group or b
            b.add_css_class("chip")
            b.connect("toggled", lambda b, tag=tag: b.get_active() and self.set_filter(tag))
            self.chips[tag] = b
            chips.append(b)
        spacer = Gtk.Box(hexpand=True)
        chips.append(spacer)
        tab = Gtk.Label(label="tab")
        tab.add_css_class("dim")
        chips.append(tab)
        box.append(chips)

        self.listbox = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE, activate_on_single_click=True)
        self.listbox.add_css_class("clips")
        self.listbox.connect("row-activated", lambda _l, row: self.pick(row.clip, True))
        self.listbox.connect("row-selected", lambda _l, row: setattr(self, "selection", row.clip.id if row else None))
        self.rows, self.spare = [], []
        self.hidden_count = 0
        column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        column.append(self.listbox)
        self.locked = self.locked_row()
        column.append(self.locked)
        scroll = Gtk.ScrolledWindow(vexpand=True, hscrollbar_policy=Gtk.PolicyType.NEVER, child=column)
        self.scroll = scroll
        scroll.get_vadjustment().connect("value-changed", lambda _a: self.scrolled())
        self.empty = Gtk.Label(label="Copy anything — it lands here", vexpand=True)
        self.empty.add_css_class("sub")
        self.preview = Gtk.ScrolledWindow(visible=False)
        self.preview.add_css_class("preview")
        overlay = Gtk.Overlay(child=scroll, vexpand=True, margin_start=8, margin_end=8)
        overlay.add_css_class("sheet")
        overlay.add_overlay(self.empty)
        overlay.add_overlay(self.preview)
        box.append(overlay)

        foot = Gtk.Box(spacing=14, margin_start=10, margin_end=14, margin_top=6, margin_bottom=6)
        gear = Gtk.Button(icon_name="emblem-system-symbolic", tooltip_text="Settings")
        gear.add_css_class("flat")
        gear.connect("clicked", lambda _b: self.show_settings())
        foot.append(gear)
        foot.append(Gtk.Box(hexpand=True))
        for k, label in (("↩", "Paste"), ("Alt↩", "Copy"), ("Ctrl Y", "Preview"), ("Del", "Delete")):
            pair = Gtk.Box(spacing=5)
            l = Gtk.Label(label=label)
            l.add_css_class("sub")
            kk = Gtk.Label(label=k)
            kk.add_css_class("key")
            pair.append(l)
            pair.append(kk)
            foot.append(pair)
        box.append(foot)
        return box

    def sep(self):
        s = Gtk.Box()
        s.add_css_class("sep")
        return s

    def set_query(self, q):
        if q != self.query:
            self.query = q
            self.reload(fresh=True)

    def set_filter(self, tag):
        if tag != self.filter:
            self.filter = tag
            self.reload(fresh=True)

    def reload(self, fresh=False):
        """Fills the list again. `fresh` is for another search or filter, which starts from the top."""
        kind = self.filter if self.filter in ("text", "image", "file") else None
        source = {"shots": "Screenshot", "downloads": "Downloads"}.get(self.filter)
        since = pro.since_hours()
        self.clips = self.db.listed(kind=kind, source=source, query=self.query or None, since_hours=since)
        self.hidden_count = self.db.count_older(since, kind=kind, source=source, query=self.query or None) if since else 0
        self.locked_label.set_label(("1 older item" if self.hidden_count == 1 else f"{self.hidden_count} older items")
                                    + " — Pro shows your whole week")
        self.devices = self.db.device_names() if any(c.origin for c in self.clips) else {}
        keep = next((i for i, c in enumerate(self.clips) if c.id == self.selection), 0)
        count = max(PAGE, keep + 1, 0 if fresh else len(self.rows))
        self.spare = self.rows + self.spare
        self.rows = []
        self.show_rows(count)
        for row in self.spare:
            row.set_visible(False)
        if fresh:
            self.scroll.get_vadjustment().set_value(0)
        self.empty.set_visible(not self.clips)
        self.empty.set_label("Copy anything — it lands here" if not self.query else "No matches")
        kept = self.selection
        if self.rows:
            self.listbox.select_row(self.rows[keep])
            kept = self.clips[keep].id  # That row may have been selected already, for the clip it showed before.
        else:
            self.listbox.unselect_all()
        self.selection = kept
        if self.previewing:
            self.show_preview()

    def show_rows(self, count):
        """Makes rows up to `count`, using ones made before: GTK never frees a row that has a menu or can be dragged."""
        for i in range(len(self.rows), min(count, len(self.clips))):
            if self.spare:
                row = self.spare.pop(0)
            else:
                row = ClipRow(self)
                self.listbox.append(row)
            row.show_clip(self.clips[i], i)
            row.set_visible(True)
            self.rows.append(row)
        self.locked.set_visible(self.hidden_count > 0 and len(self.rows) == len(self.clips))

    def scrolled(self):
        a = self.scroll.get_vadjustment()
        if len(self.rows) < len(self.clips) and a.get_value() + 3 * a.get_page_size() > a.get_upper():
            self.show_rows(len(self.rows) + PAGE)

    def selected(self):
        row = self.listbox.get_selected_row()
        return row.clip if row else None

    def move(self, d):
        if not self.rows:
            return
        row = self.listbox.get_selected_row()
        i = self.rows.index(row) if row in self.rows else 0
        self.show_rows(i + d + 10)
        target = self.rows[min(max(i + d, 0), len(self.rows) - 1)]
        self.listbox.select_row(target)
        target.grab_focus()
        self.search.grab_focus_without_selecting()
        if self.previewing:
            self.show_preview()

    def cycle_filter(self, d):
        tags = [t for t, _ in FILTERS]
        self.chips[tags[(tags.index(self.filter) + d) % len(tags)]].set_active(True)

    def delete(self, c):
        i = next((n for n, r in enumerate(self.rows) if r.clip.id == c.id), 0)
        self.db.delete(hash=c.hash)
        self.selection = self.clips[i + 1].id if i + 1 < len(self.clips) else (self.clips[i - 1].id if i > 0 else None)
        self.reload()
        self.push_peek()

    def show_preview(self):
        c = self.selected()
        if not c:
            return
        if c.image_path and not c.remote and os.path.exists(c.image_path):
            pic = Gtk.Picture.new_for_filename(c.image_path)
            pic.set_content_fit(Gtk.ContentFit.CONTAIN)
            pic.set_margin_top(12)
            pic.set_margin_bottom(12)
            child = pic
        else:
            c = self.db.whole(c) or c
            shown = c.text[:100_000] if c.kind == "text" else "\n".join(c.paths) or c.text
            if c.kind == "text" and len(shown) < len(c.text):
                shown += "\n\n… the rest is too long to preview, but it pastes in full"
            child = Gtk.Label(label=shown, selectable=True, wrap=True, xalign=0, yalign=0, margin_start=14,
                              margin_end=14, margin_top=14, margin_bottom=14)
            child.add_css_class("mono" if c.kind == "text" else "title")
        self.preview.set_child(child)
        self.preview.set_visible(True)

    def key(self, _c, keyval, _code, state):
        ctrl = bool(state & Gdk.ModifierType.CONTROL_MASK)
        alt = bool(state & Gdk.ModifierType.ALT_MASK)
        name = Gdk.keyval_name(keyval) or ""
        if self.stack.get_visible_child_name() in ("settings", "pro"):
            if name == "Escape":
                self.close_upgrade() if self.stack.get_visible_child_name() == "pro" else self.stack.set_visible_child_name("main")
                if self.stack.get_visible_child_name() == "main":
                    self.search.grab_focus()
                return True
            return False
        if name == "Down":
            self.move(1)
        elif name == "Up":
            self.move(-1)
        elif name in ("Return", "KP_Enter"):
            c = self.selected()
            if c:
                self.pick(c, not alt)
        elif name in ("Tab", "ISO_Left_Tab"):
            self.cycle_filter(-1 if state & Gdk.ModifierType.SHIFT_MASK else 1)
        elif name == "Escape":
            if self.previewing:
                self.previewing = False
                self.preview.set_visible(False)
            elif self.query:
                self.search.set_text("")
            else:
                self.hide_panel()
        elif (name == "Delete" and not self.query) or (name == "BackSpace" and ctrl):
            c = self.selected()
            if c:
                self.delete(c)
        elif ctrl and name.lower() == "y":
            self.previewing = not self.previewing
            self.show_preview() if self.previewing else self.preview.set_visible(False)
        elif ctrl and name.isdigit() and name != "0" and int(name) <= len(self.clips):
            self.pick(self.clips[int(name) - 1], not alt)
        else:
            return False
        return True

    def toggle(self):
        self.hide_panel() if self.win.get_visible() else self.show_panel()

    def show_panel(self):
        self.search.set_text("")
        self.query = ""
        self.chips["all"].set_active(True)
        self.filter = "all"
        self.previewing = False
        self.preview.set_visible(False)
        self.stack.set_visible_child_name("main")
        self.selection = None
        self.reload()
        self.unseen = 0
        self.win.set_opacity(0)
        self.win.present()
        self.shown_at = time.monotonic()
        GLib.timeout_add(30, self.place_panel)

    def place_panel(self, tries=0):
        if not self.win.get_visible():
            return False
        r = self.shell.bubble_rect() or (0, 0, 0, 0)
        a = self.shell.work_area() or (0, 0, 1920, 1080)
        w, h = 400, 410
        bx, by, bw, bh = r
        right, bottom = bx + bw / 2 > a[0] + a[2] / 2, by + bh / 2 > a[1] + a[3] / 2
        x = bx + bw - w - 9 if right else bx + 9
        y = by - h + 4 if bottom else by + bh - 4
        x = min(max(x, a[0] + 8), a[0] + a[2] - w - 8)
        y = min(max(y, a[1] + 8), a[1] + a[3] - h - 8)
        # The window may not be mapped yet, and GNOME places it once when it is: keep it see-through until it's
        # been put by the bubble twice.
        if not self.shell.place(TITLE, int(x), int(y), True) or tries == 0:
            if tries < 30:
                GLib.timeout_add(40, self.place_panel, tries + 1)
                return False
        self.shell.activate(TITLE)
        self.win.set_opacity(1)
        self.search.grab_focus()
        self.push_bubble()
        return False

    def hide_panel(self):
        if self.win.get_visible():
            self.win.set_visible(False)
            self.push_bubble()

    def focus_changed(self, *_):
        # Clicking anywhere else closes it, like the Mac panel. A moment's grace while it's being placed, and none
        # while a row's menu is open, since that takes the focus.
        if (not self.win.is_active() and self.win.get_visible() and not self.menu
                and time.monotonic() - self.shown_at > 0.4):
            self.hide_panel()
        return False

    # Row text

    def title_of(self, c):
        if c.kind == "image":
            return "Image"
        if c.kind == "file":
            return ", ".join(os.path.basename(p) for p in c.paths) or c.text
        line = next((l.strip() for l in c.text[:20000].splitlines() if l.strip()), "")[:200]
        return line.replace("https://", "").replace("http://", "") if is_url(line) else line

    def subtitle_of(self, c):
        t = self.transfers.get(c.hash)
        if t:
            return f"{'Sending to' if t.sending else 'Getting from'} {t.peer} · {human(t.done)} of {human(t.total)}"
        parts = [c.source, ago(c.created)]
        if c.origin:
            parts.insert(0, getattr(self, "devices", {}).get(c.origin) or self.db.device_names().get(c.origin, "Other device"))
        if c.remote:
            parts.append("not downloaded yet")
        elif c.kind == "file" and c.paths:
            parts.append(os.path.dirname(c.paths[0]).replace(str(Path.home()), "~", 1))
        elif c.kind == "text":
            n = c.text[:20000].count("\n") + 1
            if n > 1:
                parts.append(f"{n} lines")
        return " · ".join(p for p in parts if p)

    # Settings

    def show_settings(self):
        self.refresh_settings()
        self.stack.set_visible_child_name("settings")

    def build_settings(self):
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        head = Gtk.Box(spacing=8, margin_start=10, margin_end=16, margin_top=8, margin_bottom=8)
        back = Gtk.Button(icon_name="go-previous-symbolic")
        back.add_css_class("flat")
        back.connect("clicked", lambda _b: (self.stack.set_visible_child_name("main"), self.search.grab_focus()))
        head.append(back)
        t = Gtk.Label(label="Settings", hexpand=True, xalign=0)
        t.add_css_class("title")
        head.append(t)
        esc = Gtk.Label(label="esc")
        esc.add_css_class("dim")
        head.append(esc)
        outer.append(head)
        outer.append(self.sep())
        self.settings_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2, margin_start=16, margin_end=16,
                                    margin_bottom=16)
        outer.append(Gtk.ScrolledWindow(vexpand=True, hscrollbar_policy=Gtk.PolicyType.NEVER, child=self.settings_box))
        return outer

    def section(self, title):
        l = Gtk.Label(label=title.upper(), xalign=0)
        l.add_css_class("section")
        self.settings_box.append(l)

    def note(self, text):
        l = Gtk.Label(label=text, xalign=0, wrap=True)
        l.add_css_class("dim")
        self.settings_box.append(l)
        return l

    def switch_row(self, title, detail, active, on_set, extra=None):
        row = Gtk.Box(spacing=10, margin_top=5, margin_bottom=5)
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, hexpand=True)
        t = Gtk.Label(label=title, xalign=0)
        t.add_css_class("title")
        text.append(t)
        sub = None
        if detail is not None:
            sub = Gtk.Label(label=detail, xalign=0, wrap=True)
            sub.add_css_class("sub")
            text.append(sub)
        row.append(text)
        if extra is not None:
            row.append(extra)
        sw = Gtk.Switch(active=active, valign=Gtk.Align.CENTER)
        sw.connect("notify::active", lambda s, _p: on_set(s.get_active()))
        row.append(sw)
        self.settings_box.append(row)
        return sub

    def set_pref(self, key, on):
        Prefs.set("save." + key, on)
        self.sync_watchers()
        self.import_folders()
        self.push_peek()

    def refresh_settings(self):
        box = self.settings_box
        while box.get_first_child():
            box.remove(box.get_first_child())
        self.pro_settings()
        self.section("Save to history")
        for key, title, _sql in Prefs.CATEGORIES:
            if key in ("screenshots", "downloads", "iphone"):
                continue
            self.switch_row(title, None, Prefs.on(key), lambda on, k=key: self.set_pref(k, on))
        self.note("Turning one off stops saving it and hides what's already there, for your agents too.")
        self.section("Folders")
        self.switch_row("Screenshots", str(screenshot_folder()).replace(str(Path.home()), "~", 1), Prefs.on("screenshots"),
                        lambda on: self.set_pref("screenshots", on))
        self.switch_row("Recent downloads", str(downloads_folder()).replace(str(Path.home()), "~", 1), Prefs.on("downloads"),
                        lambda on: self.set_pref("downloads", on))
        self.switch_row("Auto-paste", "↩ pastes into the window you were in", Prefs.get("autoPaste", True),
                        lambda on: Prefs.set("autoPaste", on))
        if not self.shell.version():
            self.note("Log out and back in once so GNOME loads ClipBubble's helper: it watches copies, shows the "
                      "tile and pastes. Copies from your other machines already land on this clipboard.")

        self.section("Sync over SSH")
        self.note("Copy on one machine, paste on another, using your SSH config and keys.")
        b = Gtk.Button(label="Link iPhone…", halign=Gtk.Align.START, margin_top=4)
        b.connect("clicked", self.start_pairing)
        self.settings_box.append(b)
        self.pair_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, margin_top=4)
        self.settings_box.append(self.pair_box)
        self.show_pairing()
        self.host_labels = {}
        linked = peers.all_peers()
        hosts = [p["alias"] for p in linked] + [h for h in ssh_hosts() if not peers.peer(h)]
        names = {p["alias"]: p["name"] for p in linked}
        enabled = set(Prefs.get("sync.hosts", []))
        if not hosts:
            self.note("To link another computer, run clipbubble --link ADDRESS CODE with what its Link iPhone… shows. "
                      "Hosts in ~/.ssh/config show up here too.")
        for h in hosts:
            unlink = None
            if h in names:
                unlink = Gtk.Button(label="Unlink", valign=Gtk.Align.CENTER)
                unlink.connect("clicked", lambda _b, h=h: (peers.remove(h), self.set_host(h, False), self.refresh_settings()))
            self.host_labels[h] = self.switch_row(names.get(h, h), "", h in enabled, lambda on, h=h: self.set_host(h, on),
                                                  extra=unlink)
        if not pro.may_link_another():
            self.note("Free ClipBubble links one device. To link a different one, unlink this one first, or get Pro "
                      "to link them all.")
        self.switch_row("Pause sync", None, bool(Prefs.get("sync.paused")), self.set_paused)
        self.linked_label = self.note("")
        self.refresh_hosts()

        self.section("Tile artwork")
        self.pets = Gtk.FlowBox(min_children_per_line=7, max_children_per_line=7, homogeneous=True,
                                selection_mode=Gtk.SelectionMode.NONE, column_spacing=6, row_spacing=6, margin_top=4)
        self.settings_box.append(self.pets)
        self.fill_pets()

        self.section("AI agents (MCP)")
        self.note("Let Claude Code, Codex, Cursor and other agents on this machine search your history, including "
                  "copies from your other machines.")
        b = Gtk.Button(label="Copy setup prompt", halign=Gtk.Align.START, margin_top=4)
        b.connect("clicked", self.copy_prompt)
        self.settings_box.append(b)

        self.section("General")
        login = subprocess.run(["systemctl", "--user", "is-enabled", "clipbubble.service"], capture_output=True,
                               text=True).stdout.strip() == "enabled"
        self.switch_row("Open at login", None, login, lambda on: subprocess.run(
            ["systemctl", "--user", "enable" if on else "disable", "clipbubble.service"], capture_output=True))
        actions = Gtk.Box(spacing=10, margin_top=6)
        clear = Gtk.Button(label="Clear all history…")
        clear.connect("clicked", self.clear_all)
        actions.append(clear)
        actions.append(Gtk.Box(hexpand=True))
        quit_ = Gtk.Button(label="Quit ClipBubble")
        quit_.connect("clicked", lambda _b: self.quit_app())
        actions.append(quit_)
        self.settings_box.append(actions)

    # ClipBubble Pro

    def pro_changed(self):
        """Pro turned on or off: every list reaches a different distance back."""
        self.reload()
        self.push_peek()
        if self.stack.get_visible_child_name() == "settings":
            self.refresh_settings()
        if self.stack.get_visible_child_name() == "pro":
            self.fill_upgrade()
        return False

    def locked_row(self):
        """At the end of the list on free: how much more Pro would show."""
        b = Gtk.Button(visible=False)
        b.add_css_class("flat")
        b.add_css_class("locked")
        row = Gtk.Box(spacing=10)
        tile = Gtk.Image.new_from_icon_name("changes-prevent-symbolic")
        tile.add_css_class("lock-tile")
        row.append(tile)
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, hexpand=True, valign=Gtk.Align.CENTER)
        self.locked_label = Gtk.Label(xalign=0, ellipsize=Pango.EllipsizeMode.END)
        self.locked_label.add_css_class("title")
        text.append(self.locked_label)
        sub = Gtk.Label(label="Free shows the last 24 hours. Nothing older is deleted.", xalign=0,
                        ellipsize=Pango.EllipsizeMode.END)
        sub.add_css_class("sub")
        text.append(sub)
        row.append(text)
        unlock = Gtk.Label(label="Unlock", valign=Gtk.Align.CENTER)
        unlock.add_css_class("unlock")
        row.append(unlock)
        b.set_child(row)
        b.connect("clicked", lambda _b: self.show_upgrade("history"))
        return b

    def show_upgrade(self, reason="settings"):
        """The upgrade page, in the panel like Settings. Esc or back returns to where it opened from."""
        self.upgrade_reason = reason
        self.upgrade_back = self.stack.get_visible_child_name() if self.stack.get_visible_child_name() != "pro" else "main"
        self.fill_upgrade()
        self.stack.set_visible_child_name("pro")
        if not self.win.get_visible():
            self.show_panel()
            self.stack.set_visible_child_name("pro")
        return False

    def close_upgrade(self):
        back = getattr(self, "upgrade_back", "main")
        if back == "settings":
            self.refresh_settings()
        self.stack.set_visible_child_name(back)
        if back == "main":
            self.search.grab_focus()

    def build_upgrade(self):
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        head = Gtk.Box(spacing=8, margin_start=10, margin_end=16, margin_top=8, margin_bottom=8)
        back = Gtk.Button(icon_name="go-previous-symbolic")
        back.add_css_class("flat")
        back.connect("clicked", lambda _b: self.close_upgrade())
        head.append(back)
        t = Gtk.Label(label="ClipBubble Pro", hexpand=True, xalign=0)
        t.add_css_class("title")
        head.append(t)
        esc = Gtk.Label(label="esc")
        esc.add_css_class("dim")
        head.append(esc)
        outer.append(head)
        outer.append(self.sep())
        self.upgrade_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, margin_start=16, margin_end=16,
                                   margin_top=12, margin_bottom=16)
        outer.append(Gtk.ScrolledWindow(vexpand=True, hscrollbar_policy=Gtk.PolicyType.NEVER, child=self.upgrade_box))
        return outer

    def fill_upgrade(self):
        box = self.upgrade_box
        while box.get_first_child():
            box.remove(box.get_first_child())
        p = pro.shared()
        reason = getattr(self, "upgrade_reason", "settings")
        hero = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        hero.add_css_class("pro-hero")
        name = Gtk.Box(spacing=8)
        title = Gtk.Label(label="ClipBubble", xalign=0)
        title.add_css_class("pro-title")
        name.append(title)
        badge = Gtk.Label(label="PRO", valign=Gtk.Align.CENTER)
        badge.add_css_class("pro-badge")
        name.append(badge)
        hero.append(name)
        headline = ("You have Pro. Thank you for supporting ClipBubble!" if p.is_pro else
                    {"devices": "Free ClipBubble links one device. Pro links all of them.",
                     "history": "Search seven days of history on this computer."}.get(
                        reason, "Seven days of history and unlimited linked devices."))
        h = Gtk.Label(label=headline, xalign=0, wrap=True)
        h.add_css_class("pro-headline")
        hero.append(h)
        box.append(hero)
        for icon, head, detail in (
                ("computer-symbolic", "Every device you use",
                 "Link as many Linux computers, Macs, Windows PCs and iPhones as you like. Free links one."),
                ("document-open-recent-symbolic", "Your whole week",
                 "The history and search show all 7 days ClipBubble keeps. Free shows the last 24 hours."),
                ("emblem-favorite-symbolic", "Pay once, keep it",
                 "One key works on all your computers. The iPhone app is free.")):
            row = Gtk.Box(spacing=10)
            row.add_css_class("pro-feature")
            img = Gtk.Image.new_from_icon_name(icon)
            img.add_css_class("pro-icon")
            img.set_valign(Gtk.Align.START)
            row.append(img)
            text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, hexpand=True)
            t = Gtk.Label(label=head, xalign=0)
            t.add_css_class("title")
            text.append(t)
            d = Gtk.Label(label=detail, xalign=0, wrap=True)
            d.add_css_class("sub")
            text.append(d)
            row.append(text)
            box.append(row)
        if reason == "devices" and not p.is_pro:
            n = Gtk.Label(label="Or unlink the device you have in Settings, then link a different one for free.", wrap=True)
            n.add_css_class("dim")
            box.append(n)
        if p.is_pro:
            done = Gtk.Button(label="Done", margin_top=6)
            done.add_css_class("pro-buy")
            done.connect("clicked", lambda _b: self.close_upgrade())
            box.append(done)
            return
        buy = Gtk.Button(label=f"Buy Pro · {pro.PRICE} once", margin_top=6)
        buy.add_css_class("pro-buy")
        buy.connect("clicked", lambda _b: self.open_checkout())
        box.append(buy)
        once = Gtk.Label(label="One-time purchase. Your license key arrives by email.")
        once.add_css_class("dim")
        box.append(once)
        self.key_entry(box)

    def open_checkout(self):
        try:
            Gio.AppInfo.launch_default_for_uri(pro.CHECKOUT_URL, None)
        except GLib.Error as e:
            log(f"checkout: {e}")

    def key_entry(self, box):
        """The license key field and its Activate button, with a line for what happened."""
        row = Gtk.Box(spacing=6, margin_top=4)
        entry = Gtk.Entry(placeholder_text="License key", visibility=False, hexpand=True)
        entry.add_css_class("mono")
        button = Gtk.Button(label="Activate")
        row.append(entry)
        row.append(button)
        box.append(row)
        note = Gtk.Label(label=getattr(self, "pro_note", "") or "", xalign=0, wrap=True)
        note.add_css_class("sub")
        box.append(note)

        def go(*_):
            if not button.get_sensitive():
                return
            typed = entry.get_text()
            button.set_sensitive(False)
            button.set_label("Activating…")
            self.in_background(lambda: pro.shared().activate(typed), done)

        def done(result):
            ok, message = result
            if ok:
                entry.set_text("")
            self.pro_note = message
            button.set_sensitive(True)
            button.set_label("Activate")
            note.set_label(message)
        button.connect("clicked", go)
        entry.connect("activate", go)

    def in_background(self, work, done):
        """Network calls run off the UI thread; `done` gets the result back on it."""
        import threading

        def run():
            result = work()
            GLib.idle_add(lambda: done(result) or False)
        threading.Thread(target=run, daemon=True, name="clipbubble-license-ui").start()

    def pro_settings(self):
        p = pro.shared()
        self.section("ClipBubble Pro")
        row = Gtk.Box(spacing=10, margin_top=5, margin_bottom=5)
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, hexpand=True)
        t = Gtk.Label(label="Status", xalign=0)
        t.add_css_class("title")
        text.append(t)
        detail = ("7 days of history and unlimited linked devices." if p.is_pro else
                  "24 hours of history and one linked device. Pro unlocks seven days and unlimited devices.")
        d = Gtk.Label(label=detail, xalign=0, wrap=True)
        d.add_css_class("sub")
        text.append(d)
        row.append(text)
        badge = Gtk.Label(label=p.status_text(), valign=Gtk.Align.CENTER)
        badge.add_css_class("pro-badge" if p.is_pro else "key")
        row.append(badge)
        self.settings_box.append(row)
        if not p.is_pro:
            buttons = Gtk.Box(spacing=8, margin_top=2)
            buy = Gtk.Button(label=f"Buy Pro · {pro.PRICE} once")
            buy.add_css_class("pro-buy")
            buy.connect("clicked", lambda _b: self.open_checkout())
            buttons.append(buy)
            more = Gtk.Button(label="What's included")
            more.connect("clicked", lambda _b: self.show_upgrade("settings"))
            buttons.append(more)
            self.settings_box.append(buttons)
        key = p.record.get("key")
        if not p.is_pro:
            self.note("Activate with the license key from your receipt. One key works on all your computers.")
            self.key_entry(self.settings_box)
        if key:
            shown = "License ••••" + key[-4:] if len(key) > 4 else "License"
            line = ("Active on this computer." if p.record.get("valid") else
                    "This key was turned off, so this computer is on free. Check again, or contact support.")
            self.switch_row_less(shown, line)
            actions = Gtk.Box(spacing=8)
            note = Gtk.Label(label=getattr(self, "pro_note", "") or "", xalign=0, wrap=True)
            note.add_css_class("sub")
            check = Gtk.Button(label="Check again")
            deactivate = Gtk.Button(label="Deactivate on this computer")

            def said(message):
                self.pro_note = message if isinstance(message, str) else message[1]
                note.set_label(self.pro_note)
                check.set_sensitive(True)
                deactivate.set_sensitive(True)
                self.refresh_settings()

            def run(work):
                check.set_sensitive(False)
                deactivate.set_sensitive(False)
                self.in_background(work, said)
            check.connect("clicked", lambda _b: run(p.recheck))
            deactivate.connect("clicked", lambda _b: self.confirm_deactivate(lambda: run(p.deactivate)))
            actions.append(check)
            actions.append(deactivate)
            self.settings_box.append(actions)
            self.settings_box.append(note)
        self.note(f"One key works on all your computers. "
                  "ClipBubble checks it once a day, and never turns Pro off just because you're offline.")

    def switch_row_less(self, title, detail):
        row = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, margin_top=5, margin_bottom=5)
        t = Gtk.Label(label=title, xalign=0)
        t.add_css_class("title")
        row.append(t)
        d = Gtk.Label(label=detail, xalign=0, wrap=True)
        d.add_css_class("sub")
        row.append(d)
        self.settings_box.append(row)

    def confirm_deactivate(self, go):
        d = Gtk.AlertDialog(message="Deactivate Pro on this computer?",
                            detail="This computer goes back to free, and the key can be used on another one.",
                            buttons=["Cancel", "Deactivate"], cancel_button=0, default_button=0)

        def done(dlg, res):
            try:
                if dlg.choose_finish(res) == 1:
                    go()
            except GLib.Error:
                pass
        d.choose(self.win, None, done)

    def start_pairing(self, _b):
        if getattr(self, "pairing", None):
            self.pairing.stop()
        self.pairing = None
        if not pairing.ssh_server_on():
            self.pair_state = (None, "Start the SSH server first, so the iPhone can reach this computer. "
                                     "On Ubuntu or Debian: sudo apt install openssh-server")
        else:
            self.pairing = pairing.Server(self.engine.name, lambda name: GLib.idle_add(self.pairing_done, name),
                                          lambda: GLib.idle_add(self.pairing_done, None),
                                          on_limit=lambda: GLib.idle_add(self.pairing_limited))
            hint = pairing.firewall_hint()
            self.pair_state = (self.pairing.link(), "Scan with the iPhone's Camera, or in ClipBubble on the iPhone. "
                                                    "It needs the same Wi-Fi as this computer." + (f" {hint}." if hint else "") +
                               f"\n\nLinking another computer instead? In its Add a computer…, enter "
                               f"{self.pairing.typed_address()} and the code {peers.display_code(self.pairing.short_code)}.")
        self.show_pairing()

    def pairing_limited(self):
        self.pair_state = (self.pair_state[0], "Free ClipBubble links one device, so that one wasn't added. Unlink the "
                                               "one you have, or get ClipBubble Pro.")
        self.show_pairing()
        self.show_upgrade("devices")
        return False

    def pairing_done(self, name):
        self.pairing = None
        self.pair_state = (None, f"Linked {name}. It syncs whenever ClipBubble is open there." if name else
                           "That code expired or was mistyped too often. Press Link iPhone… for a new one.")
        self.show_pairing()
        return False

    def show_pairing(self):
        box = getattr(self, "pair_box", None)
        if box is None:
            return
        while box.get_first_child():
            box.remove(box.get_first_child())
        link, text = getattr(self, "pair_state", (None, None))
        if link:
            box.append(Gtk.Picture(paintable=qr_texture(link), can_shrink=False, halign=Gtk.Align.START))
        if text:
            l = Gtk.Label(label=text, xalign=0, wrap=True)
            l.add_css_class("dim")
            box.append(l)
        for name, key in pairing.phones():
            row = Gtk.Box(spacing=8)
            row.append(Gtk.Label(label=name, xalign=0, hexpand=True))
            b = Gtk.Button(label="Unlink")
            b.connect("clicked", lambda _b, k=key: self.unlink_phone(k))
            row.append(b)
            box.append(row)

    def unlink_phone(self, key):
        try:
            pairing.unlink(key)
            self.engine.drop_phones()
        except OSError as e:
            self.pair_state = (None, f"Couldn't unlink it: {e}")
        self.show_pairing()

    def refresh_hosts(self):
        paused = bool(Prefs.get("sync.paused"))
        for h, label in getattr(self, "host_labels", {}).items():
            st = self.engine.statuses.get(h)
            label.set_label("Paused" if paused and h in Prefs.get("sync.hosts", []) else state_text(st) if st else "")
        if getattr(self, "linked_label", None):
            names = [p.name for p in self.engine.linked]
            self.linked_label.set_label(f"This machine shows up as {self.engine.name}." +
                                        (f" Linked now: {', '.join(names)}." if names else "") +
                                        " Files up to 25 MB move on their own.")
        return False

    def set_host(self, h, on):
        # A host from ~/.ssh/config counts as a linked device once it's on. Computers already linked don't change.
        if on and not peers.peer(h) and not pro.may_link("ssh:" + h):
            GLib.idle_add(self.refresh_settings)
            self.show_upgrade("devices")
            return
        hosts = [x for x in Prefs.get("sync.hosts", []) if x != h] + ([h] if on else [])
        Prefs.set("sync.hosts", hosts)
        self.engine.post(self.engine.reconcile_links)

    def set_paused(self, on):
        Prefs.set("sync.paused", on)

        def go():
            if on:
                for s in list(self.engine.sessions):
                    s.close()
            self.engine.reconcile_links()
        self.engine.post(go)
        self.push_bubble()

    def fill_pets(self):
        self.pets.remove_all()
        current = mascots.active_id()
        for m in mascots.all_():
            try:
                f = mascots.frames(m).get("idle")
            except Exception:
                f = None
            if f and not f.startswith("text:"):
                pic = Gtk.Picture.new_for_filename(f)
            else:
                pic = Gtk.Label(label=f[5:] if f else m["name"][:2])
                pic.add_css_class("emoji")
            pic.set_size_request(30, 30)
            b = Gtk.Button(child=pic, tooltip_text=m["name"], halign=Gtk.Align.CENTER)
            b.add_css_class("artwork")
            if m["id"] == current:
                b.add_css_class("on")
            b.connect("clicked", lambda _b, mid=m["id"]: (mascots.set_active(mid), self.fill_pets(), self.push_bubble()))
            self.pets.append(b)

    def copy_prompt(self, button):
        binary = str(Path.home() / ".local/bin/clipbubble")
        prompt = (f"Connect yourself to ClipBubble, my clipboard history app, via its MCP server.\n\n"
                  f"It's a local stdio MCP server: command \"{binary}\", argument \"--mcp\". No API key or network.\n\n"
                  f"Register it with whatever agent you are:\n"
                  f"- Claude Code: claude mcp add --scope user clipbubble -- \"{binary}\" --mcp\n"
                  f"- Codex: codex mcp add clipbubble -- \"{binary}\" --mcp\n"
                  f"- Cursor, Claude Desktop, Windsurf or anything with a JSON MCP config: add\n"
                  f"  \"clipbubble\": {{ \"command\": \"{binary}\", \"args\": [\"--mcp\"] }} under \"mcpServers\"\n\n"
                  "Verify the registration by listing the available tool names. Reload MCP servers if needed. "
                  "Leave my clipboard and history untouched during setup.")
        # Marked as ours, so the prompt itself doesn't land in history.
        self.shell.set("text/plain;charset=utf-8", prompt.encode())
        button.set_label("Copied! Paste it into your agent")
        GLib.timeout_add(1600, lambda: button.set_label("Copy setup prompt") or False)

    def clear_all(self, _b):
        d = Gtk.AlertDialog(message="Clear all history?", detail="This deletes every item here, and on your linked machines.",
                            buttons=["Cancel", "Clear"], cancel_button=0, default_button=0)

        def done(dlg, res):
            try:
                if dlg.choose_finish(res) == 1:
                    self.db.delete_all()
                    self.reload()
                    self.push_peek()
            except GLib.Error:
                pass
        d.choose(self.win, None, done)

    def quit_app(self):
        self.shell.set_bubble({"visible": False})
        subprocess.run(["systemctl", "--user", "stop", "--no-block", "clipbubble.service"], capture_output=True)
        self.quit()


class ClipRow(Gtk.ListBoxRow):
    """A row of the list, for one clip after another."""
    SIZE = 22

    def __init__(self, app):
        super().__init__()
        self.app, self.clip = app, None
        box = Gtk.Box(spacing=10)
        self.picture = Gtk.Picture(content_fit=Gtk.ContentFit.COVER, overflow=Gtk.Overflow.HIDDEN)
        self.picture.set_size_request(self.SIZE, self.SIZE)
        self.picture.add_css_class("tile")
        box.append(self.picture)
        self.icon = Gtk.Image(pixel_size=15, hexpand=True)
        self.frame = Gtk.Box(hexpand=False, valign=Gtk.Align.CENTER, width_request=self.SIZE, height_request=self.SIZE)
        self.frame.append(self.icon)
        self.frame.add_css_class("tile")
        box.append(self.frame)
        self.title = Gtk.Label(xalign=0, hexpand=True, ellipsize=Pango.EllipsizeMode.END, max_width_chars=40)
        self.title.add_css_class("title")
        box.append(self.title)
        self.sub = Gtk.Label(xalign=1, ellipsize=Pango.EllipsizeMode.END, max_width_chars=12)
        self.sub.add_css_class("sub")
        box.append(self.sub)
        self.when = Gtk.Label(css_classes=["dim"])
        box.append(self.when)
        self.side = Gtk.Box(spacing=6, valign=Gtk.Align.CENTER)
        box.append(self.side)
        self.hint = Gtk.Label(css_classes=["dim"])
        box.append(self.hint)
        self.set_child(box)

        menu = Gtk.GestureClick(button=Gdk.BUTTON_SECONDARY)
        menu.connect("pressed", lambda *_: self.open_menu())
        self.add_controller(menu)
        drag = Gtk.DragSource(actions=Gdk.DragAction.COPY)
        drag.connect("prepare", self.drag_content)
        self.add_controller(drag)

    def show_clip(self, clip, index):
        self.clip = clip
        self.title.set_label(self.app.title_of(clip) or " ")
        self.when.set_label(ago(clip.created))
        self.hint.set_label(f"Ctrl {index + 1}")
        self.hint.set_visible(index < 9)
        self.show_tile()
        self.update_transfer(self.app.transfers.get(clip.hash))

    def show_tile(self):
        c, path = self.clip, self.clip.image_path
        if path and not c.remote and os.path.exists(path):
            def ready(texture):
                if texture and self.clip.hash == c.hash:
                    self.show_picture(texture)
            texture = thumb(path, 72, ready)
            if texture:
                self.show_picture(texture)
                return
        if c.kind == "file":
            ctype, _ = Gio.content_type_guess(c.paths[0] if c.paths else c.text, None)
            self.icon.set_from_gicon(Gio.content_type_get_icon(ctype))
        else:
            self.icon.set_from_icon_name("web-browser-symbolic" if is_url(c.text) else "text-x-generic-symbolic")
        self.picture.set_visible(False)
        self.frame.set_visible(True)

    def show_picture(self, texture):
        self.picture.set_paintable(texture)
        self.picture.set_visible(True)
        self.frame.set_visible(False)

    def update_transfer(self, t):
        while self.side.get_first_child():
            self.side.remove(self.side.get_first_child())
        self.set_tooltip_text(self.app.subtitle_of(self.clip))
        self.sub.set_label(getattr(self.app, "devices", {}).get(self.clip.origin, "Other device") if self.clip.origin else self.clip.source)
        self.sub.set_visible(not self.clip.remote and not t and bool(self.sub.get_label()))
        if t:
            bar = Gtk.ProgressBar(fraction=t.fraction, valign=Gtk.Align.CENTER, width_request=44)
            self.side.append(bar)
            stop = Gtk.Button(icon_name="window-close-symbolic", tooltip_text="Stop")
            stop.add_css_class("flat")
            stop.connect("clicked", lambda _b: self.app.engine.cancel_transfer(self.clip.hash))
            self.side.append(stop)
        elif self.clip.remote:
            get = Gtk.Button(label="Get", tooltip_text="Download it from the other machine")
            get.add_css_class("get")
            get.connect("clicked", lambda _b: self.app.engine.get(self.clip.hash))
            self.side.append(get)

    def drag_content(self, _src, _x, _y):
        c = self.clip
        paths = [c.image_path] if c.kind == "image" and c.image_path else c.paths
        if paths and not c.remote:
            files = [Gio.File.new_for_path(p) for p in paths if os.path.exists(p)]
            return Gdk.ContentProvider.new_for_value(Gdk.FileList.new_from_list(files)) if files else None
        return Gdk.ContentProvider.new_for_value((self.app.db.whole(c) or c).text)

    def open_menu(self):
        c, app = self.clip, self.app
        pop = Gtk.Popover(has_arrow=False)
        pop.set_parent(self)
        app.menu = pop

        def closed(p):
            app.menu = None
            GLib.idle_add(p.unparent)
            # A click elsewhere closed the menu: the panel goes too.
            GLib.timeout_add(120, app.focus_changed)
        pop.connect("closed", closed)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)

        def item(label, fn):
            b = Gtk.Button(label=label)
            b.add_css_class("flat")
            b.get_child().set_xalign(0)
            b.connect("clicked", lambda _b: (pop.popdown(), fn()))
            box.append(b)

        if not c.remote:
            item("Paste", lambda: app.pick(c, True))
            item("Copy", lambda: app.pick(c, False))
        p = c.image_path or (c.paths[0] if c.paths else None)
        if p and not c.remote and os.path.exists(p):
            item("Open", lambda: Gio.AppInfo.launch_default_for_uri("file://" + quote(p), None))
            item("Show in Files", lambda: subprocess.Popen(
                ["dbus-send", "--session", "--dest=org.freedesktop.FileManager1", "--type=method_call",
                 "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1.ShowItems",
                 f"array:string:file://{quote(p)}", "string:"]))
        t = app.transfers.get(c.hash)
        if c.remote and not t:
            item(f"Get from {app.devices.get(c.origin, 'other machine')}", lambda: app.engine.get(c.hash))
        elif c.kind != "text" and not c.remote:
            for peer in app.engine.linked:
                item(f"Send to {peer.name}", lambda d=peer.device: app.engine.send_to(c.hash, d))
        if t:
            item("Stop transfer", lambda: app.engine.cancel_transfer(c.hash))
        item("Delete", lambda: app.delete(c))
        pop.set_child(box)
        pop.popup()


def run():
    App().run([])
