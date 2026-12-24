"""History in SQLite, with the same schema and rules as the Mac app, so sync means the same thing everywhere."""
import contextlib
import hashlib
import json
import os
import shutil
import sqlite3
import sys
import threading
import time
from pathlib import Path
from typing import NamedTuple

from .filecache import Cached
from .sync import Stamp

RETENTION = 7 * 24 * 3600
HEAD = 20_000  # characters of a text its row in a list goes by
IMAGE_EXTS = {"png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "webp", "bmp"}


def _data_dir():
    if os.environ.get("CLIPBUBBLE_HOME"):
        return Path(os.environ["CLIPBUBBLE_HOME"])
    return Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "clipbubble"


DIR = _data_dir()
IMAGES = DIR / "images"
DB_PATH = DIR / "clips.sqlite"


def socket_path():
    run = os.environ.get("XDG_RUNTIME_DIR")
    if run and not os.environ.get("CLIPBUBBLE_HOME"):
        return os.path.join(run, "clipbubble.sock")
    return str(DIR / "peer.sock")


def sha(data):
    if isinstance(data, str):
        data = data.encode("utf-8")
    return hashlib.sha256(data).hexdigest()


def is_image_path(p):
    return p.rsplit(".", 1)[-1].lower() in IMAGE_EXTS if "." in p else False


class Clip(NamedTuple):
    id: int
    kind: str
    text: str
    file: str
    source: str
    created: float
    hash: str
    origin: str
    remote: bool

    @property
    def paths(self):
        return [p for p in self.text.split("\n") if p] if self.kind == "file" else []

    @property
    def image_path(self):
        if self.kind == "image":
            return self.file
        return next((p for p in self.paths if is_image_path(p)), None)


class Prefs:
    """Settings in a small JSON file. The same keys as the Mac's defaults."""
    CATEGORIES = [
        ("text", "Copied text", "kind = 'text' AND source <> 'iPhone'"),
        ("images", "Copied images", "kind = 'image' AND source <> 'iPhone'"),
        ("files", "Copied files", "kind = 'file' AND source NOT IN ('Screenshot', 'Downloads', 'iPhone')"),
        ("screenshots", "Screenshots", "source = 'Screenshot'"),
        ("downloads", "Recent downloads", "source = 'Downloads'"),
        ("iphone", "Copies from iPhone", "source = 'iPhone'"),
    ]
    _lock = threading.Lock()

    def _read(path):
        try:
            return json.loads(Path(path).read_text())
        except (OSError, ValueError):
            return {}

    # Every query asks for these, so they're parsed again only once the file has changed.
    _file = Cached(_read)

    @classmethod
    def path(cls):
        return DIR / "prefs.json"

    @classmethod
    def _held(cls):
        return cls._file.get(os.path.join(DIR, "prefs.json"))  # Several times quicker than making a Path.

    @classmethod
    def load(cls):
        return dict(cls._held())

    @classmethod
    def get(cls, key, default=None):
        return cls._held().get(key, default)

    @classmethod
    def set(cls, key, value):
        with cls._lock:
            d = cls.load()
            d[key] = value
            DIR.mkdir(parents=True, exist_ok=True)
            tmp = cls.path().with_suffix(".tmp")
            tmp.write_text(json.dumps(d, indent=1))
            os.replace(tmp, cls.path())
            cls._file.forget()

    @classmethod
    def on(cls, key):
        return cls.get("save." + key, True)

    @classmethod
    def hidden_sql(cls):
        d = cls._held()
        return "".join(f" AND NOT ({sql})" for key, _, sql in cls.CATEGORIES if not d.get("save." + key, True))


# Called with the hashes of every insert, bump or delete, from any DB in this process. The engine sets it.
changed = None


def _notify(hashes):
    if changed and hashes:
        changed(list(hashes))


_scrub_lock = threading.Lock()
_scrub_pending = False


def _scrub_soon(delay=1):
    """Scrubs soon after a delete, once for a run of them, away from the main thread."""
    global _scrub_pending
    with _scrub_lock:
        if _scrub_pending:
            return
        _scrub_pending = True
    timer = threading.Timer(delay, _scrub, (delay,))
    timer.daemon = True
    timer.start()


def _scrub(delay):
    global _scrub_pending
    with _scrub_lock:
        _scrub_pending = False
    if not DB_PATH.exists():
        return
    done = False
    try:
        db = DB(timeout=1)
        try:
            done = db.scrub()
        finally:
            db.c.close()
    except (OSError, sqlite3.Error):
        pass
    if not done and delay < 600:  # Someone was reading: try again, less and less often.
        _scrub_soon(delay * 4)


# Finding text without reading all of it
#
# A text over a few KB doesn't fit in its row: SQLite keeps the rest in a chain of pages, and reads the whole chain to
# search it. A few hundred long copies made every search read the entire history. So each long text gets a trace: a
# Bloom filter of the one to four byte runs in it. A search skips a text whose trace lacks a run of what was typed, and
# reads the others as before. A trace only ever rules a text out, and one with no trace yet is read.

LONG = 4096
_TRACE_MAX = 1 << 16
_TRACE_STEP = 1 << 15


def _runs(data):
    """A number for every run of one to four bytes in `data`, spread over 32 bits. Upper and lower case count as the
    same for the letters LIKE ignores case for, A to Z."""
    data = data.lower()
    fours = set()
    # In steps, since one call over a long text would hold up every other thread until it's done.
    for at in range(0, len(data), _TRACE_STEP):
        part = data[at:at + _TRACE_STEP + 3]
        for start in range(min(4, len(part) - 3)):
            fours.update(memoryview(part)[start:len(part) - (len(part) - start) % 4].cast("I"))

    def ends(n):
        return {int.from_bytes(end, sys.byteorder) for end in (data[:n], data[-n:])} if len(data) >= n else set()
    threes = {run & 0xFFFFFF for run in fours} | ends(3)
    pairs = {run & 0xFFFF for run in threes} | ends(2)
    return [run * spread & 0xFFFFFFFF for runs, spread in
            ((fours, 0x9E3779B1), (threes, 0x85EBCA6B), (pairs, 0xC2B2AE35), (set(data), 0x27D4EB2F)) for run in runs]


def trace(text):
    runs = _runs(text.encode("utf-8"))
    size = 1024
    while size * 4 < len(runs) and size < _TRACE_MAX:
        size *= 2
    bits, shift = bytearray(size), _shift(size)
    for spot in {run >> shift for run in runs}:
        bits[spot >> 3] |= 1 << (spot & 7)
    return bytes(bits)


def _shift(size):
    """What brings a run's 32 bits down to a spot in a trace of `size` bytes, a power of two."""
    return 33 - (size * 8).bit_length()


_trace_lock = threading.Lock()
_trace_pending = False


def trace_soon(delay=2):
    """Traces new long texts shortly after they arrive, once for a run of them, away from the main thread."""
    global _trace_pending
    with _trace_lock:
        if _trace_pending:
            return
        _trace_pending = True
    timer = threading.Timer(delay, _trace_new)
    timer.daemon = True
    timer.start()


def _trace_new():
    global _trace_pending
    with _trace_lock:
        _trace_pending = False
    if not DB_PATH.exists():
        return
    try:
        db = DB()
        try:
            db.index_texts(gently=True)
        finally:
            db.c.close()
    except (OSError, sqlite3.Error):
        pass  # They're searched the slow way until the next long copy or start tries again.


class DB:
    def __init__(self, timeout=3):
        IMAGES.mkdir(parents=True, exist_ok=True)
        os.chmod(DIR, 0o700)
        self.c = sqlite3.connect(DB_PATH, timeout=timeout, isolation_level=None, check_same_thread=False)
        self._held = None
        try:
            self._set_up()
        except BaseException:
            self.c.close()  # One left halfway through an update keeps the file locked.
            raise

    # Named so an older version, which opens this file too, neither trips over them nor undoes them. It keeps the
    # indexes up to date and its deletes take the trace along, since both are SQLite's doing.
    EXTRAS = {
        # Everything a list, a summary or a count asks about a row besides its text. In the table these come after the
        # text, so reading them there means reading past all of it.
        "clips_listed": "INDEX clips_listed ON clips(created, hash, kind, source, remote, origin)",
        "clips_long": f"INDEX clips_long ON clips(length(text)) WHERE length(text) > {LONG}",
        "traces": "TABLE traces(id INTEGER PRIMARY KEY, bits BLOB NOT NULL)",
        "traces_deleted": "TRIGGER traces_deleted AFTER DELETE ON clips BEGIN DELETE FROM traces WHERE id = OLD.id; END",
        "traces_changed": "TRIGGER traces_changed AFTER UPDATE OF text ON clips BEGIN DELETE FROM traces WHERE id = OLD.id; END",
    }

    def _set_up(self):
        self.c.execute("PRAGMA journal_mode=WAL")
        self.c.execute("PRAGMA secure_delete=ON")
        # Synced to disk when the log is folded in, not on every copy. A power cut can lose the last moments but never
        # damages the file, and a delete is folded in a second later by its scrub.
        self.c.execute("PRAGMA synchronous=NORMAL")
        if self._is_set_up():
            return
        # Another connection may have finished the update while this one waited for the write lock, so look again.
        self.c.execute("BEGIN IMMEDIATE")
        if not self._is_set_up():
            for statement in (
                    """CREATE TABLE IF NOT EXISTS clips(
                         id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
                         file TEXT, source TEXT NOT NULL DEFAULT '', hash TEXT UNIQUE NOT NULL, created REAL NOT NULL)""",
                    "CREATE INDEX IF NOT EXISTS clips_created ON clips(created)",
                    "CREATE TABLE IF NOT EXISTS forgotten(hash TEXT PRIMARY KEY, at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT NOT NULL, os TEXT NOT NULL DEFAULT '')"):
                self.c.execute(statement)
            if self.c.execute("PRAGMA user_version").fetchone()[0] < 1:
                self.c.execute("ALTER TABLE clips ADD COLUMN origin TEXT NOT NULL DEFAULT ''")
                self.c.execute("ALTER TABLE clips ADD COLUMN remote INTEGER NOT NULL DEFAULT 0")
                self.c.execute("PRAGMA user_version = 1")
            for made in self.EXTRAS.values():
                kind, rest = made.split(" ", 1)
                self.c.execute(f"CREATE {kind} IF NOT EXISTS {rest}")
        self.c.execute("COMMIT")

    def _is_set_up(self):
        names = ",".join(f"'{name}'" for name in self.EXTRAS)
        return (self.c.execute("PRAGMA user_version").fetchone()[0] >= 1 and
                self.c.execute(f"SELECT count(*) FROM sqlite_master WHERE name IN ({names})").fetchone()[0] == len(self.EXTRAS))

    @contextlib.contextmanager
    def together(self):
        """One transaction for a run of writes: all of them or none, and one trip to the disk. Listeners hear about
        them once, when they're in."""
        if self.c.in_transaction:
            yield
            return
        self.c.execute("BEGIN IMMEDIATE")
        self._held = held = []
        try:
            yield
            self.c.execute("COMMIT")
        except BaseException:
            if self.c.in_transaction:
                self.c.execute("ROLLBACK")
            raise
        finally:
            self._held = None
        _notify(held)

    def _changed(self, hashes):
        if self._held is None:
            _notify(hashes)
        else:
            self._held += hashes

    def scrub(self):
        """Deleted text also lives on in the write-ahead log, and in pages freed before `secure_delete` was on. The first
        call rewrites the file once to drop those. Every call folds the log into the database and empties it.
        False when another connection was in the way: a later call catches up."""
        try:
            if self.c.execute("PRAGMA user_version").fetchone()[0] == 1:
                self.c.execute("VACUUM")
                self.c.execute("PRAGMA user_version = 2")
        except sqlite3.OperationalError:
            pass
        try:
            return self.c.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0] == 0
        except sqlite3.OperationalError:
            return False

    def _select(self, tail, args=()):
        rows = self.c.execute("SELECT id,kind,text,file,source,created,hash,origin,remote FROM clips " + tail, args)
        return [Clip(*r[:8], bool(r[8])) for r in rows]

    def upsert(self, kind, text, file, source, hash):
        """Inserts a clip, or moves an identical existing one to the top."""
        self.c.execute("""
            INSERT INTO clips(kind,text,file,source,hash,created) VALUES(?,?,?,?,?,?)
            ON CONFLICT(hash) DO UPDATE SET created=excluded.created,
              source=CASE WHEN clips.source IN ('Screenshot', 'Downloads') THEN clips.source ELSE excluded.source END
            """, (kind, text, file, source, hash, time.time()))
        if len(text) > LONG:
            trace_soon()
        self._changed([hash])

    def insert_if_missing(self, kind, text, source, hash, created):
        """Adds a clip with its own time, unless it was deleted after that time."""
        cur = self.c.execute("""
            INSERT OR IGNORE INTO clips(kind,text,source,hash,created)
            SELECT ?,?,?,?,? WHERE NOT EXISTS (SELECT 1 FROM forgotten WHERE hash = ? AND at >= ?)
            """, (kind, text, source, hash, created, hash, created))
        if cur.rowcount > 0:
            self._changed([hash])

    # The index is named because SQLite would pick the plain one on `created` and look everything else up in the table.
    _LISTED = "FROM clips INDEXED BY clips_listed "

    def clips(self, limit=300, kind=None, source=None, query=None, since_hours=None, text="text"):
        tail, args = self._filter(kind, source, query, since_hours)
        rows = self.c.execute(f"SELECT id,kind,{text},file,source,created,hash,origin,remote {self._LISTED}{tail} "
                              "ORDER BY created DESC LIMIT ?", args + [limit])
        return [Clip(*r[:8], bool(r[8])) for r in rows]

    def listed(self, **filters):
        """As clips(), with long copied text cut after what a row in a list needs. `whole` gets the rest."""
        return self.clips(text=f"CASE kind WHEN 'text' THEN substr(text, 1, {HEAD + 1}) ELSE text END", **filters)

    def whole(self, c):
        """A listed clip with all of its text. If it's gone by now, what the list had, or None when that was cut."""
        return self.clip(hash=c.hash) or (c if len(c.text) <= HEAD else None)

    def newest(self):
        """The hash, kind and time of the newest item, or None."""
        return self.c.execute(f"SELECT hash, kind, created {self._LISTED}WHERE created >= ?{Prefs.hidden_sql()} "
                              "ORDER BY created DESC LIMIT 1", (time.time() - RETENTION,)).fetchone()

    def count_older(self, hours, kind=None, source=None, query=None):
        """How many items matching these filters are kept from before the last `hours`: what free ClipBubble hides."""
        tail, args = self._filter(kind, source, query)
        return self.c.execute(f"SELECT count(*) {self._LISTED}{tail} AND created < ?",
                              args + [time.time() - hours * 3600]).fetchone()[0]

    def _filter(self, kind, source, query, since_hours=None):
        tail = "WHERE created >= ?"
        args = [time.time() - (since_hours * 3600 if since_hours else RETENTION)]
        if kind == "image":
            tail += " AND (kind = 'image' OR (kind = 'file' AND (" + " OR ".join(f"text LIKE '%.{e}'" for e in IMAGE_EXTS) + ")))"
        elif kind:
            tail += " AND kind = ?"
            args.append(kind)
        if source:
            tail += " AND (source = ? COLLATE NOCASE OR origin IN (SELECT id FROM devices WHERE name = ? COLLATE NOCASE))"
            args += [source, source]
        hidden = Prefs.hidden_sql()
        if query:
            ruled_out = self._ruled_out(query) if kind in (None, "text") else []  # Only copied text is traced.
            q = "%" + query.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"
            # Last, and CASE keeps the order inside it too: the text is only read once nothing else has ruled the row out.
            hidden += (" AND CASE WHEN source LIKE ? ESCAPE '\\' THEN 1"
                       f" WHEN id IN ({','.join(map(str, ruled_out))}) THEN 0"
                       " ELSE text LIKE ? ESCAPE '\\' END")
            args += [q, q]
        return tail + hidden, args

    def _ruled_out(self, query):
        """The long texts whose trace shows they can't hold `query`."""
        # LIKE stops at a zero byte, and one built with ICU ignores case for more letters than a trace does.
        if "\0" in query or self.c.execute("SELECT 'É' LIKE 'é'").fetchone()[0]:
            return []
        runs = _runs(query.encode("utf-8"))
        out = []
        for id, bits in self.c.execute("SELECT id, bits FROM traces"):
            shift = _shift(len(bits))
            for run in runs:
                spot = run >> shift
                if not bits[spot >> 3] >> (spot & 7) & 1:
                    out.append(id)
                    break
        return out

    def index_texts(self, gently=False):
        """Traces every long text that has none: new ones, and all of them after an update from a version before traces.
        Only copied text, which never changes under its hash. `gently` rests between them to leave the computer alone."""
        for (id,) in self.c.execute(f"SELECT id FROM clips WHERE length(text) > {LONG} AND kind = 'text' "
                                    "AND id NOT IN (SELECT id FROM traces)").fetchall():
            started = time.monotonic()
            row = self.c.execute("SELECT text, hash FROM clips WHERE id = ?", (id,)).fetchone()
            if row:
                # By hash too: the clip could be deleted meanwhile, and its id given to another.
                self.c.execute("INSERT OR REPLACE INTO traces SELECT id, ? FROM clips WHERE id = ? AND hash = ?",
                               (trace(row[0]), id, row[1]))
            if gently:
                time.sleep(time.monotonic() - started)

    def clip(self, id=None, hash=None):
        if hash is not None:
            r = self._select("WHERE hash = ?", (hash,))
        else:
            r = self._select("WHERE id = ?" + Prefs.hidden_sql(), (id,))
        return r[0] if r else None

    def exists(self, hash):
        return self.c.execute("SELECT 1 FROM clips WHERE hash = ?", (hash,)).fetchone() is not None

    def _remove_files(self, tail, args=()):
        for (file,) in self.c.execute("SELECT file FROM clips WHERE file IS NOT NULL AND " + tail, args).fetchall():
            if os.path.dirname(file) == str(IMAGES):
                try:
                    os.remove(file)
                except OSError:
                    pass

    def delete(self, id=None, hash=None):
        if hash is None:
            row = self.c.execute("SELECT hash FROM clips WHERE id = ?", (id,)).fetchone()
            hash = row and row[0]
        if hash is None or not self.exists(hash):
            return
        with self.together():
            self.c.execute("INSERT OR REPLACE INTO forgotten(hash, at) VALUES(?, ?)", (hash, time.time()))
            self._remove_files("hash = ?", (hash,))
            self.c.execute("DELETE FROM clips WHERE hash = ?", (hash,))
            self._changed([hash])
        _scrub_soon()

    def delete_all(self):
        with self.together():
            self._changed([h for (h,) in self.c.execute(f"SELECT hash {self._LISTED}")])
            self.c.execute(f"INSERT OR REPLACE INTO forgotten(hash, at) SELECT hash, ? {self._LISTED}", (time.time(),))
            self._remove_files("1")
            self.c.execute("DELETE FROM traces")
            self.c.execute("DELETE FROM clips")
        shutil.rmtree(DIR / "incoming", ignore_errors=True)
        _scrub_soon()

    def prune(self):
        cutoff = time.time() - RETENTION
        with self.together():
            self._remove_files("created < ?", (cutoff,))
            self.c.execute("DELETE FROM clips WHERE created < ?", (cutoff,))
            self.c.execute("DELETE FROM forgotten WHERE at < ?", (cutoff - 86400,))
        self._sweep(cutoff)
        _scrub_soon()

    def _sweep(self, cutoff):
        """Images with no row, which older versions saved with Copied images off, and downloads cut off and never
        resumed. Only ones older than the window, so a capture or a transfer in progress is safe."""
        kept = {os.path.basename(file) for (file,) in self.c.execute("SELECT file FROM clips WHERE file IS NOT NULL")}
        for folder in (IMAGES, DIR / "incoming"):
            try:
                found = [f for f in os.scandir(folder) if f.name not in kept]
            except OSError:
                continue
            for f in found:
                try:
                    if f.stat().st_mtime < cutoff:
                        os.unlink(f.path)
                except OSError:
                    pass

    # Sync

    def stamps(self, including_waiting=True, since=0):
        """including_waiting=False leaves out synced items whose bytes haven't arrived, so peers offer them again."""
        since = max(since, time.time() - RETENTION)
        waiting = "" if including_waiting else " AND remote = 0"
        out = {h: Stamp(h, t, False) for h, t in self.c.execute(
            f"SELECT hash, created {self._LISTED}WHERE created >= ?{waiting}{Prefs.hidden_sql()}", (since,))}
        for h, t in self.c.execute("SELECT hash, at FROM forgotten WHERE at >= ?", (since,)):
            s = Stamp(h, t, True)
            if s.beats(out.get(h)):
                out[h] = s
        return list(out.values())

    def look_up(self, hash):
        """What's known about a hash: its latest stamp or None, whether it's in history, and whether it still waits
        for its bytes."""
        created, remote, at = self.c.execute(
            "SELECT created, remote, (SELECT at FROM forgotten WHERE hash = ?) FROM (SELECT 1) LEFT JOIN clips ON hash = ?",
            (hash, hash)).fetchone()
        best = None if created is None else Stamp(hash, created, False)
        if at is not None and (gone := Stamp(hash, at, True)).beats(best):
            best = gone
        return best, created is not None, bool(remote)

    def stamp(self, hash):
        return self.look_up(hash)[0]

    def allowed(self, kind, source):
        hidden = Prefs.hidden_sql()
        return not hidden or self.c.execute("SELECT 1 FROM (SELECT ? AS kind, ? AS source) WHERE 1" + hidden,
                                            (kind, source)).fetchone() is not None

    def insert(self, e, origin):
        names = e.text if e.kind == "file" else ""
        self.c.execute("""
            INSERT INTO clips(kind,text,source,hash,created,origin,remote) VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(hash) DO UPDATE SET created = max(created, excluded.created)
            """, (e.kind, e.text if e.kind == "text" else names, e.source, e.hash, e.time, origin, 1 if e.blobs else 0))
        if len(e.text) > LONG:
            trace_soon()
        self._changed([e.hash])

    def bump(self, hash, to):
        self.c.execute("UPDATE clips SET created = ? WHERE hash = ? AND created < ?", (to, hash, to))
        self._changed([hash])

    def tombstone(self, st):
        with self.together():
            self._remove_files("hash = ? AND created <= ?", (st.hash, st.time))
            gone = self.c.execute("DELETE FROM clips WHERE hash = ? AND created <= ?", (st.hash, st.time)).rowcount
            self.c.execute("INSERT INTO forgotten(hash, at) VALUES(?, ?) ON CONFLICT(hash) DO UPDATE SET at = max(at, excluded.at)",
                           (st.hash, st.time))
            self._changed([st.hash])
        if gone:
            _scrub_soon()

    def received(self, hash, file=None, text=None):
        if text is not None:
            self.c.execute("UPDATE clips SET remote = 0, text = ? WHERE hash = ?", (text, hash))
        else:
            self.c.execute("UPDATE clips SET remote = 0, file = ? WHERE hash = ?", (file, hash))
        self._changed([hash])

    def save_device(self, id, name, os_name):
        """Whether this was news: a device not seen before, or one with a new name."""
        return self.c.execute("INSERT INTO devices(id,name,os) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, "
                              "os=excluded.os WHERE name != excluded.name OR os != excluded.os", (id, name, os_name)).rowcount > 0

    def devices(self):
        return self.c.execute("SELECT id, name, os FROM devices").fetchall()

    def device_names(self):
        return dict(self.c.execute("SELECT id, name FROM devices"))
