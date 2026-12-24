"""Times the Linux app on made-up histories. Never reads a real one. Not a test: unittest discovery skips it.

    python3 tests/bench.py [--sizes 300,3000,20000] [--only store,link,…] [--json out.json]
    python3 tests/bench.py --code /path/to/another/Linux --json before.json    # the same script on another version
    python3 tests/bench.py --compare before.json after.json                    # a Markdown table

`idle` and `idle-linked` start the whole app, which answers on the local network, and `ui` needs GTK 4 and a display, so
they run only when named. Use a container: xvfb-run dbus-run-session python3 tests/bench.py --only ui,idle,idle-linked
Point BENCH_TMP at a folder on a real disk: many systems keep /tmp in memory, where syncing to disk costs nothing."""
import argparse
import json
import os
import random
import resource
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve()
DAY = 86400
# Ordinary letters: a word that starts with a rare one lets SQLite skip ahead, and looks faster than people see.
RARE, NOWHERE, COMMON = "tresoneh", "entresto", "report"


# A made-up history

def png(width, height, seed):
    """A picture that decodes, a little different for each seed."""
    def part(kind, body):
        return len(body).to_bytes(4, "big") + kind + body + zlib.crc32(kind + body).to_bytes(4, "big")
    row = b"\0" + bytes((x * 7 // 3 + seed) & 0xF8 for x in range(width * 3))
    head = width.to_bytes(4, "big") + height.to_bytes(4, "big") + b"\x08\x02\0\0\0"
    return (b"\x89PNG\r\n\x1a\n" + part(b"IHDR", head) + part(b"tEXt", b"id\0" + str(seed).encode())
            + part(b"IDAT", zlib.compress(row * height, 1)) + part(b"IEND", b""))


def make_history(home, count, seed=11):
    """`count` clips over a week as version 2.3.0 stores them, with a delete remembered for every five."""
    import hashlib
    rnd = random.Random(seed)
    home = Path(home)
    (home / "images").mkdir(parents=True)
    shots = home / "Screenshots"
    shots.mkdir()
    letters = "etaoinshrdlucmfwypvbgkjqx"
    words = ["".join(rnd.choices(letters, range(25, 0, -1), k=rnd.randint(2, 10))) for _ in range(3000)]
    words = [COMMON, "error", "the"] + [w for w in words if RARE not in w and NOWHERE not in w]
    weights = [1 / (i + 3) for i in range(len(words))]
    pool = rnd.choices(words, weights, k=200_000)
    lines = []
    for i in range(8000):
        at = rnd.randrange(len(pool) - 40)
        lines.append(f"2026-01-{i % 28 + 1:02d} {rnd.choice(('INFO', 'WARN', 'ERROR'))} {rnd.getrandbits(48):x} "
                     + " ".join(pool[at:at + rnd.randint(4, 24)]) + "\n")
    now = time.time()
    big = set(rnd.sample(range(count), min(300, count // 10)))
    rare = set(rnd.sample(range(count), 3))
    rows, devices = [], [("mac-1", "Studio Mac", "macos"), ("phone-1", "iPhone", "ios")]
    for i in range(count):
        created = now - 60 - (count - i) * (7 * DAY - 7200) / count
        pick, file, remote = rnd.random(), None, 0
        origin = rnd.choice(("mac-1", "phone-1")) if rnd.random() < 0.3 else ""
        if i in big:
            size = int(10_000 * 100 ** rnd.random())
            if rnd.random() < 0.1:
                text = rnd.randbytes(size // 2).hex()
            else:
                at, parts, have = rnd.randrange(len(lines)), [], 0
                while have < size:
                    parts.append(lines[at])
                    have += len(lines[at])
                    at = rnd.randrange(len(lines)) if rnd.random() < 0.2 else (at + 1) % len(lines)
                text = "".join(parts)
            kind, source = "text", rnd.choice(("Terminal", "Code", "Firefox"))
        elif pick < 0.82:
            at = rnd.randrange(len(pool) - 60)
            text = " ".join(pool[at:at + min(60, int(rnd.lognormvariate(2.4, 0.9)) + 1)])
            if rnd.random() < 0.1:
                text = "https://example.com/" + text.replace(" ", "/")
            kind, source = "text", rnd.choice(("Terminal", "Code", "Firefox", "Slack", "Notes"))
        elif pick < 0.88:
            text, kind, source = f"/home/me/work/{pool[i]}/{pool[i + 1]}-{i}.pdf", "file", "Files"
        elif pick < 0.92:
            text, kind, source = f"/home/me/Downloads/{pool[i]}-{i}.zip", "file", "Downloads"
        elif pick < 0.96:
            p = shots / f"Screenshot {i}.png"
            text, kind, source, origin = str(p), "file", "Screenshot", ""
        else:
            text, kind, source = "", "image", "Firefox"
        if i in rare:
            text += f" {RARE} "
            kind = "text"
        if kind == "image":
            data = png(320, 200, i)
            digest = hashlib.sha256(data).hexdigest()
            file, hash_ = str(home / "images" / (digest + ".png")), "i:" + digest
            Path(file).write_bytes(data)
        elif source == "Screenshot" and kind == "file":
            # A few real ones at full size; the rest are links to them, so 20,000 clips fit on a small disk.
            first = shots / f"full {i % 12}.png"
            if not first.exists():
                first.write_bytes(png(2560, 1440, i % 12))
            os.link(first, text)
            hash_ = "f:" + hashlib.sha256(text.encode()).hexdigest()
        else:
            hash_ = ("t:" if kind == "text" else "f:") + hashlib.sha256(f"{i} {text}".encode()).hexdigest()
        if origin and kind == "file":
            text, remote = os.path.basename(text), 1
        rows.append((kind, text, file, source, hash_, created, origin, remote))
    c = sqlite3.connect(home / "clips.sqlite", isolation_level=None)
    c.executescript("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=OFF;
        CREATE TABLE clips(
          id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
          file TEXT, source TEXT NOT NULL DEFAULT '', hash TEXT UNIQUE NOT NULL, created REAL NOT NULL);
        CREATE INDEX clips_created ON clips(created);
        CREATE TABLE forgotten(hash TEXT PRIMARY KEY, at REAL NOT NULL);
        CREATE TABLE devices(id TEXT PRIMARY KEY, name TEXT NOT NULL, os TEXT NOT NULL DEFAULT '');
        ALTER TABLE clips ADD COLUMN origin TEXT NOT NULL DEFAULT '';
        ALTER TABLE clips ADD COLUMN remote INTEGER NOT NULL DEFAULT 0;
        PRAGMA user_version = 2;
        BEGIN;
    """)
    c.executemany("INSERT INTO clips(kind,text,file,source,hash,created,origin,remote) VALUES(?,?,?,?,?,?,?,?)", rows)
    c.executemany("INSERT INTO forgotten VALUES(?,?)",
                  [("t:" + hashlib.sha256(b"gone %d" % i).hexdigest(), now - rnd.random() * 6 * DAY) for i in range(count // 5)])
    c.executemany("INSERT INTO devices VALUES(?,?,?)", devices)
    c.execute("COMMIT")
    c.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    c.close()
    (home / "prefs.json").write_text(json.dumps({"corner": "br", "autoPaste": True, "sync.hosts": []}, indent=1))


# Timing

RESULTS = []


def note(name, value, unit="ms"):
    RESULTS.append([name, value, unit])


def timed(name, fn, reps=9, setup=None, budget=1.5, least=3):
    """The median of up to `reps` runs, stopping early once a slow one has used up its time."""
    took, end = [], time.perf_counter() + budget
    while len(took) < reps and (len(took) < min(least, reps) or time.perf_counter() < end):
        arg = (setup(),) if setup else ()
        t = time.perf_counter()
        fn(*arg)
        took.append((time.perf_counter() - t) * 1000)
    note(name, statistics.median(took))


def peak_mb():
    with open("/proc/self/status") as f:
        return next(int(line.split()[1]) / 1024 for line in f if line.startswith("VmHWM"))


def forget_peak():
    with open("/proc/self/clear_refs", "w") as f:
        f.write("5")


def wait_for(cond, seconds=60):
    end = time.time() + seconds
    while not cond():
        if time.time() > end:
            raise TimeoutError
        time.sleep(0.002)


# Sections. Each runs in its own process, on its own copy of the history.

def store_section():
    from clipbubble import store
    t = time.perf_counter()
    db = store.DB()
    note("open a 2.3.0 history the first time", (time.perf_counter() - t) * 1000)
    getattr(db, "index_texts", lambda: None)()
    store._scrub_soon = lambda *a, **k: None  # Timed on its own below, and it must not land in another timing.
    from clipbubble import mcp, pro, sync
    timed("open it again", lambda: store.DB().c.close())
    listed = getattr(db, "listed", db.clips)

    def shown(free=False, **k):
        """What the panel asks for on each keystroke: the list, and on free how many older items match."""
        listed(since_hours=24 if free else None, **k)
        if free:
            db.count_older(24, **k)
    timed("list: all", lambda: shown())
    timed("list: all, on free", lambda: shown(free=True))
    timed("list: images", lambda: shown(kind="image"))
    timed("list: screenshots", lambda: shown(source="Screenshot"))
    for q, name in ((COMMON, "a common word"), (RARE, "a rare word"), (NOWHERE, "no match")):
        timed(f"search: {name}", lambda q=q: shown(query=q))
        timed(f"search: {name}, on free", lambda q=q: shown(free=True, query=q))
    timed("search: files + no match", lambda: shown(kind="file", query=NOWHERE))
    timed("search: typing 8 letters", lambda: [shown(query=RARE[:i]) for i in range(1, 9)], reps=3)
    timed("search: typing 8 letters, on free", lambda: [shown(free=True, query=RARE[:i]) for i in range(1, 9)], reps=3)
    timed("newest item", lambda: db.clips(limit=1), reps=200)
    timed("stamps()", lambda: db.stamps(including_waiting=False))
    mine = db.stamps()
    timed("reconcile with the same history", lambda: sync.reconcile(mine, mine))
    pro._shared = pro.Pro(forced=True).bootstrap()
    server = mcp.Server()
    timed("mcp: clipboard_history, limit 100", lambda: server.call("clipboard_history", {"limit": 100}))
    timed("mcp: clipboard_history, no match", lambda: server.call("clipboard_history", {"query": NOWHERE}))

    try:
        import gi
        gi.require_version("GdkPixbuf", "2.0")
    except (ImportError, ValueError):
        pass
    else:
        for source, name in (("Screenshot", "a 2560×1440 screenshot"), ("Firefox", "a small image")):
            row = db.c.execute("SELECT id FROM clips WHERE source = ? AND (kind = 'image' OR kind = 'file' AND text LIKE '/%.png') "
                               "AND remote = 0 LIMIT 1", (source,)).fetchone()
            if row:
                timed(f"mcp: clipboard_get, {name}", lambda: server.call("clipboard_get", {"id": row[0]}), reps=5)

    made = iter(range(10 ** 9))

    def new():
        n = next(made)
        return "text", f"bench {n}", None, "Bench", f"t:bench{n}"
    timed("write: a new copy", lambda a: db.upsert(*a), setup=new, reps=100)
    timed("write: a new 1 MB copy", lambda a: db.upsert(a[0], "log line %s\n" % a[1] * 60_000, None, "Bench", a[4] + "big"), setup=new)
    timed("write: copy the same again", lambda: db.upsert("text", "bench 0", None, "Bench", "t:bench0"), reps=100)
    timed("write: bump", lambda: db.bump("t:bench1", time.time()), reps=100)
    timed("delete one", lambda h: db.delete(hash=h), reps=50,
          setup=lambda: (a := new(), db.upsert(*a))[0][4])
    timed("prune, nothing old", db.prune)
    db.c.execute("UPDATE clips SET created = created - 8 * 86400 WHERE id % 20 = 0")
    timed("prune, 5% old", db.prune, reps=1, budget=0)
    timed("clear all history", db.delete_all, reps=1, budget=0)


def scrub_section():
    from clipbubble import store
    db = store.DB()

    def deleted():
        db.upsert("text", "x" * 200, None, "Bench", "t:scrub")
        db.c.execute("DELETE FROM clips WHERE hash = 't:scrub'")
    timed("scrub after a delete", lambda _: db.scrub(), setup=deleted)


def wire_section():
    from clipbubble import engine, store, sync
    db = store.DB()
    stamps = db.stamps()
    frame = (sync.SUMMARY, stamps)
    data = sync.encode(frame)

    def read(data, step):
        r, n = sync.FrameReader(), 0
        for i in range(0, len(data), step):
            n += len(r.feed(data[i:i + step]))
        return n
    timed("wire: encode the summary", lambda: sync.encode(frame))
    timed("wire: decode the summary", lambda: read(data, 65536))
    big = Path(os.environ["CLIPBUBBLE_HOME"]) / "25mb.bin"
    big.write_bytes(os.urandom(25 << 20))

    def chunks():
        u, out = engine.Upload("f:x", 0, big, 0), []
        while not u.done:
            out.append(sync.encode(u.next_chunk()))
        u.f.close()
        return out
    timed("wire: encode 25 MB of chunks", chunks)
    all_ = b"".join(chunks())
    timed("wire: decode 25 MB of chunks", lambda: read(all_, 65536))


class Peer:
    """A linked device played by hand."""

    def __init__(self, e, name, summary=()):
        import socket
        from clipbubble import engine, sync
        self.sync = sync
        self.sock, theirs = socket.socketpair()
        self.reader, self.seen, self.got, self.files = sync.FrameReader(), threading.Condition(), {}, {}
        threading.Thread(target=self._read, daemon=True).start()
        fd = theirs.detach()
        self.session = engine.Session(fd, fd, e)
        e.post(lambda: e.begin(self.session))
        self.send((sync.HELLO, sync.Hello(sync.PROTO, name, name, "ios", "2.3.0", time.time())))
        self.send((sync.SUMMARY, list(summary)))
        self.settled()

    def _read(self):
        s = self.sync
        while True:
            try:
                data = self.sock.recv(1 << 20)
            except OSError:
                return
            if not data:
                return
            for code, p in self.reader.feed(data):
                if code == s.FETCH:
                    threading.Thread(target=self._serve, args=p, daemon=True).start()
                with self.seen:
                    self.got[code] = self.got.get(code, 0) + 1
                    self.seen.notify_all()

    def _serve(self, h, index, offset):
        data = self.files[h]
        for at in range(offset, len(data), self.sync.CHUNK_SIZE):
            self.send((self.sync.CHUNK, (h, index, at, len(data), data[at:at + self.sync.CHUNK_SIZE])))

    def send(self, *frames):
        self.sock.sendall(b"".join(self.sync.encode(f) for f in frames))

    def settled(self):
        """Waits until the engine has read everything sent so far."""
        with self.seen:
            before = self.got.get(self.sync.PONG, 0)
        self.send((self.sync.PING, 1.0))
        with self.seen:
            if not self.seen.wait_for(lambda: self.got.get(self.sync.PONG, 0) > before, 120):
                raise TimeoutError


def link_section():
    import hashlib
    from clipbubble import engine, store, sync
    e = engine.Engine("Bench")
    news = []
    e.on_received = lambda: news.append(1)
    rnd = random.Random(5)
    db = store.DB()
    peer = Peer(e, "peer-1", db.stamps())
    from clipbubble import pro
    pro.shared()

    def items(n):
        now, out = time.time() - 3600, []
        for i in range(n):
            text = " ".join(rnd.choices(("alpha", "beta", "gamma", "delta", "omega"), k=20)) + str(rnd.random())
            out.append((sync.PUT, sync.Entry("t:" + hashlib.sha256(text.encode()).hexdigest(), now + i / 100, "text", text, "Notes", "peer-1")))
        return out
    for n in (1, 100, 1000):
        def take(frames):
            peer.send(*frames)
            peer.settled()
        news.clear()
        runs = 3 if n > 1 else 30
        wal = Path(os.environ["CLIPBUBBLE_HOME"]) / "clips.sqlite-wal"
        db.scrub()
        before = io_bytes()
        timed(f"link: receive {n} item{'s' * (n > 1)}", take, reps=runs, setup=lambda n=n: items(n), budget=30)
        note(f"link: disk written for {n}", (io_bytes() - before) / runs / 1024, "KB")
        note(f"link: list refreshes asked for by {n}", len(news) / runs, "calls")

    def deletes(n):
        return [(sync.TOMBSTONE, sync.Stamp(f[1].hash, time.time(), True)) for f in take_first(n)]

    def take_first(n):
        frames = items(n)
        peer.send(*frames)
        peer.settled()
        return frames

    def take(frames):
        peer.send(*frames)
        peer.settled()
    timed("link: receive 1000 deletes", take, reps=3, setup=lambda: deletes(1000), budget=30)
    body = os.urandom(25 << 20)

    def file_in():
        n = rnd.random()
        h = f"f:{n}"
        peer.files[h] = body
        peer.send((sync.PUT, sync.Entry(h, time.time() - 60, "file", f"{n}.bin", "Files", "peer-1", (sync.Blob(f"{n}.bin", len(body), ""),))))
        wait_for(lambda: (c := db.clip(hash=h)) and not c.remote)
    timed("link: receive a 25 MB file", file_in, reps=3)

    def first_sync():
        """Everything here goes to a device that has none of it."""
        p = Peer(e, f"empty-{rnd.random()}")
        p.sock.close()
    forget_peak()
    before = peak_mb()
    timed("link: send the whole history", first_sync, reps=3, budget=6)
    note("link: extra memory for that", peak_mb() - before, "MB")

    # The app writes from its own connections. How much work each write causes the sync thread a second later.
    e._watch_other_writers()
    time.sleep(1.5)
    cpu, n = time.process_time(), 4
    for i in range(n):
        db.c.execute("INSERT INTO clips(kind,text,hash,created) VALUES('text','w',?,?)", (f"t:w{i}", time.time()))
        time.sleep(1.1)
    note("sync thread: work after each local copy", (time.process_time() - cpu) * 1000 / n)


def io_bytes():
    with open("/proc/self/io") as f:
        return next(int(line.split()[1]) for line in f if line.startswith("write_bytes"))


def process_section():
    def start(*args):
        subprocess.run([sys.executable, "-m", "clipbubble", *args], check=True, capture_output=True)
    subprocess.run([sys.executable, "-m", "clipbubble", "--version"], capture_output=True)
    timed("start: python alone", lambda: subprocess.run([sys.executable, "-c", "pass"]), budget=4)
    timed("start: --version", lambda: start("--version"), budget=4)
    timed("start: --status", lambda: start("--status"), budget=4)
    firsts, calls = [], []
    for _ in range(9):
        t = time.perf_counter()
        p = subprocess.Popen([sys.executable, "-m", "clipbubble", "--mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

        def ask(method, params):
            p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}) + "\n")
            p.stdin.flush()
            return json.loads(p.stdout.readline())
        ask("initialize", {})
        firsts.append((time.perf_counter() - t) * 1000)
        t = time.perf_counter()
        ask("tools/call", {"name": "clipboard_history", "arguments": {"limit": 20}})
        calls.append((time.perf_counter() - t) * 1000)
        p.stdin.close()
        p.wait()
        p.stdout.close()
    note("start: --mcp until it answers", statistics.median(firsts))
    note("mcp: first clipboard_history", statistics.median(calls))


def clipboard_section():
    try:
        from gi.repository import GLib  # noqa: F401
        from clipbubble.shell import Shell
    except ImportError:
        return

    class Quiet:
        """The shell extension's side of the bus, answering at once."""
        def call_sync(self, *a):
            return True
    shell = Shell.__new__(Shell)
    from gi.repository import Gio
    shell.Gio, shell.bus = Gio, Quiet()
    image = os.urandom(1 << 20)
    timed("clipboard: hand over a 1 MB image", lambda: shell.set("image/png", image), least=1)
    text = image.hex().encode()[:1 << 20]
    timed("clipboard: hand over 1 MB of text", lambda: shell.set("text/plain;charset=utf-8", text), least=1)


def memory_section():
    """What one long-lived process holds after each job, and the most it needed. A process per job."""
    jobs = {
        "list": "db = store.DB(); keep = getattr(db, 'listed', db.clips)()",
        "search, no match": f"db = store.DB(); keep = getattr(db, 'listed', db.clips)(query='{NOWHERE}')",
        "prune": "db = store.DB(); store._scrub_soon = lambda *a: None; db.prune()",
        "stamps": "db = store.DB(); keep = db.stamps()",
    }
    code = ("import sys, time\nfrom clipbubble import store\nstore.DB()\n"
            "def mem(k):\n    return next(int(l.split()[1]) / 1024 for l in open('/proc/self/status') if l.startswith(k))\n"
            "open('/proc/self/clear_refs', 'w').write('5')\na = mem('VmRSS')\n{}\nprint(mem('VmHWM') - a, mem('VmRSS') - a)")
    for name, job in jobs.items():
        out = subprocess.run([sys.executable, "-c", code.format(job)], check=True, capture_output=True, text=True).stdout.split()
        note(f"memory: {name}, most needed", float(out[0]), "MB")


IDLE = """
import ctypes, os, sys
ctypes.CDLL(None).prctl(0x59616d61, ctypes.c_ulong(-1), 0, 0, 0)  # Lets strace look at it.
from clipbubble import engine, pro
pro.install()
e = engine.Engine()
e.start()
sys.stdin.readline()
os._exit(0)
"""


def idle_section(linked=False):
    """The sync engine with nothing to do: alone, or as the side a Direct Sync peer has dialled."""
    seconds = int(os.environ.get("BENCH_IDLE", "30"))
    home = Path(os.environ["CLIPBUBBLE_HOME"])
    other = home / "other"
    other.mkdir()

    def usage(pid):
        """Wakeups and CPU by thread, since one that ends takes its numbers along."""
        switches, cpu = {}, {}
        for t in Path(f"/proc/{pid}/task").iterdir():
            try:
                switches[t.name] = sum(int(line.split()[1]) for line in (t / "status").read_text().splitlines() if "ctxt_switches" in line)
                cpu[t.name] = int((t / "schedstat").read_text().split()[0]) / 1e6
            except (FileNotFoundError, ProcessLookupError):
                pass  # It ended meanwhile.
        io = dict(line.split(": ") for line in Path(f"/proc/{pid}/io").read_text().splitlines())
        rss = next(int(line.split()[1]) / 1024 for line in Path(f"/proc/{pid}/status").read_text().splitlines() if line.startswith("VmRSS"))
        return switches, cpu, int(io["write_bytes"]) / 1024, int(io["syscr"]) + int(io["syscw"]), rss

    def run(at, name):
        return subprocess.Popen([sys.executable, "-c", IDLE], stdin=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                env=dict(os.environ, CLIPBUBBLE_HOME=str(at), CLIPBUBBLE_DEVICE_NAME=name))

    def watch(proc, name):
        a = usage(proc.pid)
        time.sleep(seconds)
        b = usage(proc.pid)
        for what, was, now, unit in (("wakeups", a[0], b[0], ""), ("CPU", a[1], b[1], "ms")):
            note(f"idle {name}: {what} a minute", sum(n - was.get(t, 0) for t, n in now.items()) * 60 / seconds, unit)
        note(f"idle {name}: disk written a minute", (b[2] - a[2]) * 60 / seconds, "KB")
        if shutil.which("strace"):
            out = home / "strace.txt"
            s = subprocess.Popen(["strace", "-c", "-f", "-o", str(out), "-p", str(proc.pid)], stderr=subprocess.DEVNULL)
            time.sleep(seconds / 3)
            s.send_signal(2)
            s.wait()
            # Its last line: % time, seconds, usecs/call, calls, and errors if any. Nothing at all when there were no calls.
            total = (out.read_text().splitlines() or ["0 0 0 0"])[-1].split()
            note(f"idle {name}: system calls a minute", int(total[3]) * 180 / seconds, "")
        note(f"idle {name}: memory", b[4], "MB")

    if not linked:
        first = run(home, "First")
        time.sleep(20)  # What it does once after starting isn't idling.
        watch(first, "alone")
        first.kill()
        first.wait()
        return
    pair = run(home, "First"), run(other, "Second")
    time.sleep(3)
    import socket
    with socket.socket(socket.AF_UNIX) as c:
        c.connect(str(home / "peer.sock.direct"))
        c.sendall(b"Q")
        with c.makefile() as f:
            subprocess.run([sys.executable, "-m", "clipbubble", "--link", f.readline().strip()], check=True, capture_output=True,
                           env=dict(os.environ, CLIPBUBBLE_HOME=str(other)))
            f.readline()
    time.sleep(20)
    # Both ends keep the connection the smaller device ID dialled, so the other one was called.
    ids = [(at / "device-id").read_text() for at in (home, other)]
    watch(pair[0] if ids[0] > ids[1] else pair[1], "linked")
    for p in pair:
        p.kill()
        p.wait()


def ui_section():
    """The panel itself, on a real display. From a keystroke to the frame that shows it."""
    from clipbubble import pro, ui
    from gi.repository import GLib
    from clipbubble.store import DB
    pro._shared = pro.Pro(forced=True).bootstrap()
    getattr(DB(), "index_texts", lambda: None)()
    started = time.perf_counter()
    app = ui.App()
    app.engine.start = lambda: None   # No network here; `idle` covers it.
    app.shell.place = lambda *a: True
    app.shell.activate = lambda *a: True
    ctx = GLib.MainContext.default()

    def paint():
        """Runs the main loop until the window has drawn what changed."""
        drawn = []
        clock = app.win.get_frame_clock()
        sig = clock.connect("after-paint", lambda _c: drawn.append(1))
        app.win.queue_draw()
        while not drawn:
            ctx.iteration(True)
        clock.disconnect(sig)

    def settle(seconds=0.3):
        end = time.time() + seconds
        while time.time() < end:
            ctx.iteration(False)
            time.sleep(0.001)

    def go():
        app.win.present()
        paint()
        note("ui: start to the first list", (time.perf_counter() - started) * 1000)
        settle(1)
        app.win.set_visible(False)
        settle()
        ui._thumbs.clear()
        t = time.perf_counter()
        app.show_panel()
        paint()
        note("ui: open the panel, pictures not loaded yet", (time.perf_counter() - t) * 1000)
        settle(1.5)
        app.shown_at = time.monotonic() + 1e6

        def again():
            app.reload()
            paint()
        timed("ui: rebuild the list", again)

        def typed(q):
            def go():
                app.search.set_text(q)
                paint()
            return go
        for q, name in ((COMMON, "a common word"), (RARE, "a rare word"), (NOWHERE, "no match")):
            timed(f"ui: type {name}", lambda _, q=q: typed(q)(), setup=lambda: (typed("")(), None)[1])
        typed("")()

        def held():
            import gc
            settle()
            gc.collect()
            with open("/proc/self/status") as f:
                return next(int(line.split()[1]) / 1024 for line in f if line.startswith("VmRSS"))
        before = held()
        for _ in range(20):
            again()
        note("ui: memory never given back after 20 rebuilds", max(0, held() - before), "MB")

        busy = time.thread_time()
        for _ in range(20):
            app.engine.on_received()
            app.engine.on_new()
        while ctx.pending():
            ctx.iteration(False)
        settle(0.6)
        note("ui: main thread busy when 20 synced items arrive", (time.thread_time() - busy) * 1000)
        note("ui: memory", held(), "MB")
        os.write(1, (json.dumps(RESULTS) + "\n").encode())
        os._exit(0)

    app.connect_after("activate", lambda _a: GLib.idle_add(go))
    app.run([])


SECTIONS = {"store": store_section, "scrub": scrub_section, "wire": wire_section, "link": link_section, "process": process_section,
            "clipboard": clipboard_section,
            "memory": memory_section, "idle": idle_section, "idle-linked": lambda: idle_section(linked=True), "ui": ui_section}
USUAL = ["store", "scrub", "wire", "link", "process", "memory", "clipboard"]
# These don't depend on how long the history is, so they run once.
ONCE = {"clipboard", "idle", "idle-linked"}


def compare(before, after):
    a, b = json.loads(Path(before).read_text()), json.loads(Path(after).read_text())

    def show(r):
        if r is None:
            return "–"
        v, unit = r[1], r[2]
        return (f"{v:,.0f}" if v >= 100 else f"{v:.1f}" if v >= 10 else f"{v:.2f}") + (" " + unit if unit else "")
    for size in a:
        old, new = ({r[0]: r for r in d.get(size, [])} for d in (a, b))
        print(f"\n### {int(size):,} clips\n\n| | Before | After | |\n| --- | ---: | ---: | ---: |")
        for name in old:
            x, y = old[name], new.get(name)
            ratio = "" if y is None else f"{x[1] / y[1]:.1f}×" if y[1] > 0.0005 and x[1] > 0.0005 else "to zero" if x[1] > 0.0005 else ""
            print(f"| {name} | {show(x)} | {show(y)} | {ratio} |")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--sizes", default="300,3000,20000")
    ap.add_argument("--only", default=",".join(USUAL))
    ap.add_argument("--code", default=str(HERE.parents[1]), help="the Linux folder to time")
    ap.add_argument("--json")
    ap.add_argument("--compare", nargs=2)
    ap.add_argument("--section", help=argparse.SUPPRESS)
    args = ap.parse_args()
    if args.compare:
        return compare(*args.compare)
    if args.section:
        sys.path.insert(0, args.code)
        SECTIONS[args.section]()
        print(json.dumps(RESULTS))
        return
    names, out = args.only.split(","), {}
    with tempfile.TemporaryDirectory(prefix="clipbubble-bench-", dir=os.environ.get("BENCH_TMP")) as work:
        for size in args.sizes.split(","):
            made = Path(work) / f"history-{size}"
            made.mkdir()
            make_history(made, int(size))
            out[size] = []
            for name in names:
                if name in ONCE and len(out) > 1:
                    continue
                home = Path(work) / "home"
                shutil.copytree(made, home, copy_function=os.link)
                # Linked pictures are only read. The database is written, so it gets its own copy.
                for f in ("clips.sqlite", "prefs.json"):
                    (home / f).unlink()
                    shutil.copy(made / f, home / f)
                # History keeps full paths, so point the pictures at this copy.
                c = sqlite3.connect(home / "clips.sqlite")
                c.execute("UPDATE clips SET file = replace(file, ?, ?) WHERE file IS NOT NULL", (str(made), str(home)))
                c.execute("UPDATE clips SET text = replace(text, ?, ?) WHERE source = 'Screenshot'", (str(made), str(home)))
                c.commit()
                c.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                c.close()
                env = dict(os.environ, CLIPBUBBLE_HOME=str(home), HOME=str(home), PYTHONPATH=args.code,
                           CLIPBUBBLE_DOWNLOADS=str(home / "Downloads"), CLIPBUBBLE_DEVICE_NAME="Bench")
                run = subprocess.run([sys.executable, str(HERE), "--section", name, "--code", args.code], env=env,
                                     stdout=subprocess.PIPE, text=True)
                shutil.rmtree(home)
                if run.returncode:
                    print(f"{name} failed", file=sys.stderr)
                    continue
                rows = json.loads(run.stdout.splitlines()[-1])
                out[size] += rows
                for r in rows:
                    print(f"{int(size):>6}  {r[0]:<48} {r[1]:>12,.3f} {r[2]}", flush=True)
            shutil.rmtree(made)
    if args.json:
        Path(args.json).write_text(json.dumps(out, indent=1))


if __name__ == "__main__":
    main()
