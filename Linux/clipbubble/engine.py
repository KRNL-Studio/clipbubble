"""Links this machine's history with ClipBubble elsewhere over Direct Sync or SSH.

Engine state is touched only on the engine thread, which runs posted callables in order, like the Mac's serial
queue. Each session has a reader thread and a writer thread; writes put control frames ahead of file chunks."""
import collections
import filecmp
import itertools
import os
import queue
import re
import shutil
import socket
import subprocess
import threading
import time
from pathlib import Path

from . import direct, filecache, peers, store, sync
from .store import DB, DIR, IMAGES, sha
from .sync import CHUNK, Entry, Hello, Stamp, Blob

VERSION = "2.3.0"
OWED_AHEAD = 4 << 20  # bytes of a first sync kept ready for the link


def log(line):
    path = DIR / "sync.log"
    try:
        if path.exists() and path.stat().st_size > 1_000_000:
            os.replace(path, path.with_suffix(".log.1"))
        with open(path, "a") as f:
            f.write(time.strftime("%Y-%m-%dT%H:%M:%SZ ", time.gmtime()) + line + "\n")
    except OSError:
        pass


def _ask_downloads_dir(_path=None):
    try:
        out = subprocess.run(["xdg-user-dir", "DOWNLOAD"], capture_output=True, text=True, timeout=2).stdout.strip()
        if out and out != str(Path.home()):
            return Path(out)
    except (OSError, subprocess.SubprocessError):
        pass
    return Path.home() / "Downloads"


# Every received file asks, so xdg-user-dir runs again only once the settings it reads have changed.
_downloads = filecache.Cached(_ask_downloads_dir)


def downloads_dir():
    if os.environ.get("CLIPBUBBLE_DOWNLOADS"):
        return Path(os.environ["CLIPBUBBLE_DOWNLOADS"])
    return _downloads.get(Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "user-dirs.dirs")


def received_folder(device):
    return downloads_dir() / "ClipBubble" / safe_file_name(device)


def safe_file_name(raw):
    """A name from another machine can't climb out of its folder or hide itself."""
    s = raw.replace("/", "_").replace("\\", "_").replace(":", "_")
    s = "".join(ch for ch in s if ch not in "\r\n\0")
    s = s.lstrip(".").strip()
    # A long name is cut before its extension, so the file still opens with the right app.
    if len(s) > 200:
        ext = numbered(s)[2]
        tail = "." + ext if ext else ""
        s = s[:200 - len(tail)].strip() + tail
    return s or "file"


def numbered(name):
    """A name split for numbering: "shot (3).png" is "shot", 3, "png". Extensions are short and have no spaces."""
    base, dot, ext = name.rpartition(".")
    if not dot or not base or not ext or len(ext) > 10 or " " in ext:
        base, ext = name, ""
    m = re.search(r"(?<=.) \(([0-9]{1,6})\)$", base)
    if not m:
        return base, 1, ext
    return base[:m.start()], int(m.group(1)), ext


def unique_path(folder, name):
    """A free name in `folder`. A clash gets " (2)", " (3)" and so on, counting on from a number the name already
    has rather than stacking another one on."""
    p = folder / name
    base, start, ext = numbered(name)
    n = max(2, start + 1)
    while p.exists():
        p = folder / (f"{base} ({n}).{ext}" if ext else f"{base} ({n})")
        n += 1
    return p


def same_file(path, name, folder):
    """A file in `folder` with the same name, give or take a " (n)", and the same bytes as `path`."""
    base, _, ext = numbered(name)
    try:
        others = os.listdir(folder)
    except OSError:
        return None
    for other in others:
        b, _, e = numbered(other)
        if b == base and e == ext and same_bytes(folder / other, path):
            return folder / other
    return None


def same_bytes(a, b):
    """Whether two regular files hold the same bytes."""
    try:
        return os.path.isfile(a) and os.path.isfile(b) and filecmp.cmp(a, b, shallow=False)
    except OSError:
        return False


class Engine:
    def __init__(self, name=None):
        self.q = queue.Queue()
        self.device = direct.device_id(DIR)
        self.name = name or os.environ.get("CLIPBUBBLE_DEVICE_NAME") or socket.gethostname()
        self.direct_peers = direct.DirectPeers(DIR)
        self.direct_server = None
        self.discovery = None
        self.direct_control = None
        self.sessions = []
        self.single_peer = False
        self.links = {}
        self.sent_at = {}
        self.hooked = False
        self.db = None
        # Puts a synced item on the clipboard. Swapped by tests so they never touch the real one.
        self.apply = lambda clip: None
        # History changed, or a device's name did.
        self.on_received = lambda: None
        # After on_received: that change was an item arriving or moving up, which the bubble announces.
        self.on_new = lambda: None
        self.on_status = lambda: None
        # Called on the engine thread with {hash: Transfer} about four times a second while files move.
        self.on_transfers = lambda transfers: None
        self.statuses = {}
        self.linked = []
        self.wanted = set()
        self.ticking = False
        self.last_transfers = {}
        self.held = None
        self.thread = threading.Thread(target=self._run, name="clipbubble-sync", daemon=True)
        self.thread.start()

    def _run(self):
        self.db = DB(timeout=30)  # Nobody watches this thread, and an item it can't write is lost until the next link.
        while True:
            self._safely(self.q.get())

    def post(self, fn):
        self.q.put(fn)

    def drop_phones(self):
        """A phone just lost its key. Which session was its isn't known, so all of them drop and the others link again."""
        self.post(lambda: [s.close() for s in list(self.sessions) if s.peer and s.peer.os == "ios"])

    # Hosts

    def set_single_peer(self, limited):
        """Called on the engine thread. Keep saved pairings when returning to Free."""
        if self.single_peer == limited:
            return
        self.single_peer = limited
        if limited:
            for session in [s for s in self.sessions if s.peer][1:]:
                session.close()
        else:
            for link in self.links.values():
                link.redial()

    def accepts_peer(self, device):
        return not self.single_peer or all(not s.peer or s.peer.device.lower() == device.lower() for s in self.sessions)

    def start(self):
        from . import pro
        store.trace_soon(10)
        def update_links():
            self.post(lambda: self.set_single_peer(not pro.is_pro()))
        pro.shared().on_change.append(update_links)
        update_links()
        self.post(self._serve_socket)
        self.post(self._serve_direct)
        self.post(self.reconcile_links)
        self.post(self._watch_other_writers)

    def _watch_other_writers(self):
        """Agents (clipbubble --mcp) write history from their own process. SQLite's data_version moves when another
        connection commits, so looking costs next to nothing. The same look notices hosts added from a terminal and a
        license entered there. It happens when a file changes, so an idle app isn't woken for it."""
        from . import pro
        version = hosts = None
        looked = checked_all = time.time()

        def check():
            nonlocal version, hosts, looked, checked_all
            pro.shared().reload()
            # clipbubble --link (another process) adds a host: start linking without a restart.
            now_hosts = (store.Prefs.get("sync.paused", False), store.Prefs.get("sync.hosts", []),
                         self.direct_peers.all())
            if now_hosts != hosts:
                hosts = now_hosts
                self.reconcile_links()
            v = self.db.c.execute("PRAGMA data_version").fetchone()[0]
            if v == version:
                return
            first, version = version is None, v
            # What another process copies or deletes carries the time it did, so only the last moments need a look.
            # The whole history gets one too, at most every ten minutes, for anything written with an older time.
            now = time.time()
            since, looked = min(looked, now) - 60, now
            if not 0 <= now - checked_all < 600:
                since, checked_all = 0, now
            if not first and any(s.summarized for s in self.sessions):
                self.catch_up(self.db.stamps(since=since))

        try:
            pro.shared().path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        except OSError:
            pass
        changes = filecache.Changes([DIR, pro.shared().path.parent])

        def tick():
            busy = 5
            while True:
                self.post(check)
                if busy:
                    # A commit shows a moment after the file changes, so keep looking for a few seconds.
                    time.sleep(1)
                    busy = 5 if changes.seen() else busy - 1
                else:
                    busy = 5 if changes.wait(60) else 0

        threading.Thread(target=tick, daemon=True, name="clipbubble-watch").start()

    def catch_up(self, stamps):
        """Sends every linked device what it doesn't have yet out of these."""
        for s in self.sessions:
            if s.summarized:
                for st in stamps:
                    if st.beats(s.known.get(st.hash)):
                        self.send(st, s)

    def reconcile_links(self):
        paused = store.Prefs.get("sync.paused", False)
        want = set() if paused else set(store.Prefs.get("sync.hosts", []))
        self.drop_untrusted_direct(paused)
        want = {a for a in want if not a.startswith("direct:") or
                (self.direct_server and self.direct_peers.by_id(a[7:]))}
        for alias in list(self.links):
            if alias not in want:
                self.links.pop(alias).stop()
        for alias in want:
            if alias not in self.links:
                link = DirectLink(alias, self) if alias.startswith("direct:") else HostLink(alias, self)
                self.links[alias] = link
                link.connect()
        self.publish_status()

    def drop_untrusted_direct(self, paused=False):
        trusted = {p.id: p.fingerprint for p in self.direct_peers.all()}
        for session in list(self.sessions):
            peer = session.direct_peer
            if peer and (paused or trusted.get(peer.id) != peer.fingerprint):
                session.close()

    def publish_status(self):
        self.statuses = {a: l.state for a, l in self.links.items()}
        self.linked = [s.peer for s in self.sessions if s.peer]
        try:
            peers.write_status(self.statuses, state_text, self.name, store.Prefs.get("sync.paused", False))
        except OSError:
            pass
        self.on_status()

    # Manual transfers

    def get(self, h):
        """Get: downloads an item that's still on another device, whatever its size."""
        def go():
            self.wanted.add(h)
            s = next((s for s in self.sessions if h in s.offered), None)
            if s:
                s.download(self.make_download(s.offered[h], s, False))
                self.watch_transfers()
        self.post(go)

    def send_to(self, h, device):
        """Send to: asks a linked device to fetch one of this machine's items now."""
        def go():
            s = next((s for s in self.sessions if s.summarized and s.peer and s.peer.device == device), None)
            if not s:
                return
            st = self.db.stamp(h)
            if st and st.beats(s.known.get(h)):
                self.send(st, s)
            s.send((sync.OFFER, h))
        self.post(go)

    def cancel_transfer(self, h):
        """Stops a transfer either way and throws away what arrived."""
        def go():
            self.wanted.discard(h)
            for s in self.sessions:
                if s.is_transferring(h):
                    s.cancel_download(h)
                    s.cancel_upload(h)
                    s.send((sync.CANCEL, h))
            self.publish_transfers()
        self.post(go)

    def make_download(self, e, s, apply):
        return Download(e.hash, e.kind, [b.name for b in e.blobs], [b.sha for b in e.blobs], [b.size for b in e.blobs],
                        s.peer.name if s.peer else "Device", apply)

    def watch_transfers(self):
        """Progress ticks only while something is moving, so an idle link costs nothing."""
        if self.ticking:
            return self.publish_transfers()
        self.ticking = True

        def tick():
            while self.ticking:
                self.post(self.publish_transfers)
                time.sleep(0.25)

        threading.Thread(target=tick, daemon=True, name="clipbubble-progress").start()

    def publish_transfers(self):
        all_ = {}
        for s in self.sessions:
            for h, t in s.transfers().items():
                all_.setdefault(h, t)
        if not all_:
            self.ticking = False
        if all_ != self.last_transfers:
            self.last_transfers = all_
            self.on_transfers(all_)

    def _serve_socket(self):
        path = store.socket_path()
        try:
            os.unlink(path)
        except OSError:
            pass
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        old = os.umask(0o177)
        try:
            srv.bind(path)
        finally:
            os.umask(old)
        srv.listen(8)

        def accept():
            while True:
                c, _ = srv.accept()
                f = c.detach()
                self.post(lambda f=f: self.begin(Session(f, f, self)))

        threading.Thread(target=accept, daemon=True, name="clipbubble-accept").start()

    def _serve_direct(self):
        from . import pairing

        def accepted(stream, peer):
            self.post(lambda: self.begin(Session(None, None, self, stream, peer)))

        identity = direct.DirectIdentity(DIR, self.device)
        self.direct_server = direct.DirectServer(identity, self.direct_peers, self.name, accepted,
                                                 pairing.approve_direct, peers.enable_direct)
        self.discovery = direct.DirectDiscovery(identity, self.name, self.direct_server.port, pairing.addresses())
        self.direct_control = pairing.DirectControl(self.direct_server)

    # Sessions

    def begin(self, s):
        if s.direct_peer:
            trusted = self.direct_peers.by_id(s.direct_peer.id)
            if not trusted or trusted.fingerprint != s.direct_peer.fingerprint or not self.accepts_peer(s.direct_peer.id):
                s.close()
                return
        if store.Prefs.get("sync.paused", False) and s.link is None:
            s.close()
            return
        self.sessions.append(s)
        self._hook()
        s.start(Hello(sync.PROTO, self.device, self.name, "linux", VERSION, time.time()), self.db.stamps(including_waiting=False))

    def ended(self, s):
        if s in self.sessions:
            self.sessions.remove(s)
        if s.link:
            s.link.session_ended(s)
        elif s.direct_peer:
            link = self.links.get(s.direct_peer.alias)
            if link:
                link.caller_left()
        self.publish_status()

    def _hook(self):
        if not self.hooked:
            self.hooked = True
            store.changed = lambda hashes: self.post(lambda: self.broadcast(hashes))

    def broadcast(self, hashes):
        ready = [s for s in self.sessions if s.summarized]
        for h in set(hashes) if ready else ():
            st = self.db.stamp(h)
            if st is None:
                continue
            for s in ready:
                if st.beats(s.known.get(h)):
                    self.send(st, s)

    def send_owed(self, s):
        """What a device is missing when it links can be the whole week, so it goes a few MB at a time as the link
        takes it, not all into memory at once. A copy made meanwhile doesn't wait behind it."""
        while s.owed and not s.closed and s.waiting < OWED_AHEAD:
            st = s.owed.popleft()
            if st.beats(s.known.get(st.hash)):
                self.send(st, s, more=True)
        s.flush()

    def send(self, st, s, more=False):
        """`more` is for one of many: the link may wait for others to go out with it, until `flush`."""
        if st.deleted:
            s.known[st.hash] = st
            s.send((sync.TOMBSTONE, st), more)
            return
        c = self.db.clip(hash=st.hash)
        if c is None or not self.db.allowed(c.kind, c.source):
            return
        e = self.entry(c)
        if e is None:
            return
        s.known[st.hash] = st
        if e.blobs:
            s.fetchable.add(st.hash)
        if not c.origin and time.time() - c.created < 10:
            self.sent_at[st.hash] = time.time()
        s.send((sync.PUT, e), more)

    def entry(self, c):
        origin = c.origin or self.device
        if c.kind == "text":
            # Only an old version stores more than this. Sent, it would drop the link on every reconnect.
            if len(c.text.encode()) > sync.MAX_TEXT:
                return None
            return Entry(c.hash, c.created, "text", c.text, c.source, origin)
        # Offered before its bytes are here, an item is a dead end for every device after this one.
        if c.remote:
            return None
        if c.kind == "image":
            if not c.file or not os.path.exists(c.file):
                return None
            h = c.hash[2:]
            return Entry(c.hash, c.created, "image", "", c.source, origin, (Blob(h + ".png", os.path.getsize(c.file), h),))
        names = "\n".join(os.path.basename(p) for p in c.paths)
        blobs = tuple(Blob(os.path.basename(p), os.path.getsize(p), "") for p in self.blob_files(c))
        return Entry(c.hash, c.created, "file", names, c.source, origin, blobs)

    def blob_files(self, c):
        if c.kind == "image":
            return [c.file] if c.file else []
        return [p for p in c.paths if os.path.isabs(p) and os.path.isfile(p)]

    # Frames

    def handle_all(self, frames, s):
        """Frames that came in together. A run of items goes into history as one write, and is news once."""
        for items, run in itertools.groupby(frames, lambda f: f[0] in (sync.PUT, sync.TOMBSTONE)):
            run = list(run)
            if not items or len(run) == 1:
                self._handle_each(run, s)
                continue
            self.held = held = []

            def write():
                with self.db.together():
                    self._handle_each(run, s)
            self._safely(write)
            self.held = None
            if self.on_received in held:
                self._safely(self.on_received)
            for fn in held:
                if fn is not self.on_received:
                    self._safely(fn)

    def _handle_each(self, frames, s):
        for f in frames:
            if s.closed:
                return
            self._safely(lambda: self.handle(f, s))

    @staticmethod
    def _safely(fn):
        """One bad frame or file must not stop sync, nor the frames that came in with it: the peer won't send them again."""
        try:
            fn()
        except Exception as e:
            log(f"error: {e!r}")

    def _tell(self, fn):
        """Calls it now, or once the run of items being written is in: the panel and the clipboard are slow, and read
        history through connections of their own."""
        if self.held is None:
            fn()
        else:
            self.held.append(fn)

    def handle(self, frame, s):
        code, p = frame
        if s.direct_peer and s.peer is None and code != sync.HELLO:
            s.close()
            return
        if code == sync.HELLO:
            if p.proto != sync.PROTO:
                log(f"{p.name} speaks protocol {p.proto}, this machine {sync.PROTO}")
                if s.link:
                    s.link.mismatch = p.version
                s.close()
                return
            if p.device == self.device or not self.accepts_peer(p.device) or (s.direct_peer and p.device != s.direct_peer.id):
                s.close()
                return
            old = next((o for o in self.sessions if o is not s and o.peer and o.peer.device == p.device), None)
            if old:
                if old.direct_peer and s.direct_peer and bool(old.link) != bool(s.link):
                    # Both ends select the connection dialed by the smaller device ID.
                    if bool(s.link) != (self.device < p.device):
                        s.close()
                        return
                    old.close()
                elif old.link or s.link:
                    s.close()
                    return
                else:
                    old.close()
            s.peer = p
            s.offset = p.clock - time.time()
            if abs(s.offset) > 30:
                log(f"{p.name}'s clock is {int(s.offset)} s off")
            if self.db.save_device(p.device, p.name, p.os):
                self.share((p.device, p.name, p.os), s)
            if p.reads_devices:
                for d in self.db.devices():
                    if d[0] != p.device:
                        s.send((sync.DEVICE, tuple(d)))
            if s.link:
                s.link.hello_received(p)
            elif s.direct_peer and s.direct_peer.alias in self.links:
                self.links[s.direct_peer.alias].redial()  # It called first. The link shows that and stops dialling.
            log(f"linked with {p.name} ({p.os} {p.version})")
            self.publish_status()
        elif code == sync.SUMMARY:
            if s.peer is None:
                s.close()
                return
            for st in p:
                if st.beats(s.known.get(st.hash)):
                    s.known[st.hash] = st
            s.summarized = True
            mine = sync.reconcile(self.db.stamps(), p)
            s.owed.extend(sorted(mine, key=lambda x: x.time))
            self.send_owed(s)
            log(f"reconciled with {s.peer.name}: sending {len(mine)}, {len(p)} known there")
        elif code == sync.PUT:
            self.received(p, s)
        elif code == sync.TOMBSTONE:
            if not p.deleted:
                s.close()
                return
            if p.beats(s.known.get(p.hash)):
                s.known[p.hash] = p
            stamp, has_row, _ = self.db.look_up(p.hash)
            if sync.merge(stamp, has_row, p) == "delete":
                s.cancel_download(p.hash)
                self.db.tombstone(p)
                self._tell(self.on_received)
        elif code == sync.FETCH:
            h, index, offset = p
            c = self.db.clip(hash=h)
            # A put on this link is the only way in, so naming a hash or a path reaches nothing else.
            ok = h in s.fetchable and c and not c.remote and self.db.allowed(c.kind, c.source)
            files = self.blob_files(c) if ok else []
            if index >= len(files) or not s.upload(h, index, files[index], offset):
                s.send((sync.CANCEL, h))
            else:
                self.watch_transfers()
        elif code == sync.CHUNK:
            done = s.chunk(*p)
            if done:
                self.finished(done, s)
        elif code == sync.CANCEL:
            s.cancel_upload(p)
            s.cancel_download(p)
        elif code == sync.APPLIED:
            t = self.sent_at.pop(p, None)
            if t:
                log(f"applied on {s.peer.name if s.peer else 'peer'} in {int((time.time() - t) * 1000)} ms")
        elif code == sync.PING:
            s.send((sync.PONG, p))
        elif code == sync.OFFER:
            c = self.db.clip(hash=p)
            if p in s.offered and c and c.remote:
                s.download(self.make_download(s.offered[p], s, False))
                self.watch_transfers()
        elif code == sync.DEVICE:
            if s.peer is None:
                s.close()
                return
            if p[0] not in (self.device, s.peer.device) and self.db.save_device(*p):
                self.share(p, s)
                self.on_received()

    def share(self, device, s):
        """Passes news of a device on to the other links, so a device two hops away still shows its name.
        Only news travels, so names settle after one pass however the devices are linked."""
        for o in self.sessions:
            if o is not s and o.peer and o.peer.reads_devices and o.peer.device != device[0]:
                o.send((sync.DEVICE, device))

    def received(self, e, s):
        st = e.stamp
        if st.beats(s.known.get(e.hash)):
            s.known[e.hash] = st
        now = time.time()
        if e.time < now - store.RETENTION:
            return
        stamp, has_row, waiting = self.db.look_up(e.hash)
        newest = self.db.newest()
        fresh = now - (e.time - s.offset) < 10 and e.time > (newest[2] if newest else 0)
        action = sync.merge(stamp, has_row, st)
        new = False
        if action == "delete":
            return
        if action == "ignore":
            if not waiting:
                return
        elif action == "bump":
            self.db.bump(e.hash, e.time)
            new = True
            if fresh and not waiting:
                self._tell(lambda: self.apply_now(e.hash, s))
        else:
            if not self.db.allowed(e.kind, e.source):
                return
            if e.kind == "file":
                e = e._replace(text="\n".join(safe_file_name(n) for n in e.text.split("\n") if n))
            self.db.insert(e, "" if e.origin == self.device else e.origin)
            waiting = bool(e.blobs)
            new = True
            if e.kind == "text" and fresh:
                self._tell(lambda: self.apply_now(e.hash, s))
        # Still missing its bytes, whether new here or left over from a link that dropped mid-download.
        if e.blobs and waiting:
            s.offered[e.hash] = e
            if e.size <= sync.AUTO_FETCH_LIMIT or e.hash in self.wanted:
                s.download(self.make_download(e, s, fresh))
                self.watch_transfers()
        self._tell(self.on_received)
        if new:
            self._tell(self.on_new)

    def apply_now(self, h, s):
        c = self.db.clip(hash=h)
        if c:
            self.apply(c)
            s.send((sync.APPLIED, h))

    def finished(self, d, s):
        self.wanted.discard(d.hash)
        s.offered.pop(d.hash, None)
        if d.kind == "image":
            self.db.received(d.hash, file=d.paths[0])
        else:
            self.db.received(d.hash, text="\n".join(d.paths))
        newest = self.db.newest()
        if d.apply and not d.bounced and newest and newest[0] == d.hash:
            self.apply_now(d.hash, s)
        self.on_received()

    def serve_stdio(self):
        """--peer-stdio: one session on stdin and stdout, with no UI. For tests and interop checks."""
        done = threading.Event()

        def go():
            s = Session(os.dup(0), os.dup(1), self)
            s.on_close = done.set
            self.begin(s)

        self.post(go)
        done.wait()


class HostLink:
    """One host from ~/.ssh/config: runs ssh, retries with backoff, turns ssh's errors into a status."""
    POSIX = ("sh -c 'for p in \"$HOME/.local/bin/clipbubble\" \"$HOME/Applications/ClipBubble.app/Contents/MacOS/ClipBubble\" "
             "/Applications/ClipBubble.app/Contents/MacOS/ClipBubble; do [ -x \"$p\" ] && exec \"$p\" --peer; done; "
             "echo CLIPBUBBLE_NOT_INSTALLED >&2; exit 127'")
    WINDOWS = '"%LOCALAPPDATA%\\Programs\\ClipBubble\\ClipBubble.exe" --peer'

    def __init__(self, alias, engine):
        self.alias = alias
        self.engine = engine
        self.proc = None
        self.session = None
        self.stderr = ""
        self.backoff = 1.0
        self.timer = None
        self.stopped = False
        self.mismatch = None
        self.state = ("connecting", "")

    @property
    def windows(self):
        return store.Prefs.get("sync.os." + self.alias) == "windows"

    def connect(self):
        if self.stopped or self.proc or self.alias.startswith("-"):
            return
        self._set(("connecting", ""))
        # A computer linked with --link brings its own key, user and pinned identity; anything else is ~/.ssh/config's.
        args = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=2"] + (peers.ssh_args(self.alias) or ["--", self.alias]) \
            + [self.WINDOWS if self.windows else self.POSIX]
        try:
            self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                         start_new_session=True)
        except OSError:
            self._set(("offline", time.time() + self.backoff))
            self._retry()
            return
        self.stderr = ""
        proc = self.proc

        def read_err():
            with proc.stderr as err:
                for line in err:
                    if len(self.stderr) < 8192:
                        self.stderr += line.decode("utf-8", "replace")

        def wait():
            proc.wait()
            self.engine.post(lambda: self._exited(proc))

        threading.Thread(target=read_err, daemon=True).start()
        threading.Thread(target=wait, daemon=True).start()
        self.session = Session(os.dup(proc.stdout.fileno()), os.dup(proc.stdin.fileno()), self.engine)
        proc.stdout.close()
        proc.stdin.close()
        self.session.link = self
        self.engine.begin(self.session)

    def hello_received(self, h):
        self.backoff = 1.0
        self.mismatch = None
        peers.mark_live(self.alias)
        self._set(("live", h.name))

    def session_ended(self, s):
        if self.session is s:
            self.session = None
            if self.proc:
                self.proc.terminate()

    def _exited(self, proc):
        if proc is not self.proc:
            return
        was_live = self.state[0] == "live"
        self.proc = None
        if self.session:
            s, self.session = self.session, None
            s.close()
        if self.stopped:
            return
        err = self.stderr
        if not self.windows and ("is not recognized" in err or "CommandNotFoundException" in err):
            store.Prefs.set("sync.os." + self.alias, "windows")
            self.connect()
            return
        if self.mismatch:
            nxt = ("version", self.mismatch)
        else:
            nxt = classify(err, self.windows) or ("offline", time.time() + (1 if was_live else self.backoff))
        if err.strip():
            log(f"{self.alias}: {err.strip()[-300:]}")
        if nxt[0] not in TRANSIENT:
            self.backoff = max(self.backoff, 60)
        if was_live:
            self.backoff = 1.0
        self._set(nxt)
        self._retry()

    def _retry(self):
        delay = self.backoff
        self.backoff = min(self.backoff * 2, 300)
        self.timer = threading.Timer(delay, lambda: self.engine.post(self.connect))
        self.timer.daemon = True
        self.timer.start()

    def redial(self):
        if not self.stopped and not self.proc:
            if self.timer:
                self.timer.cancel()
            self.backoff = 1.0
            self.connect()

    def stop(self):
        self.stopped = True
        if self.timer:
            self.timer.cancel()
        if self.session:
            self.session.close()
        if self.proc:
            self.proc.terminate()

    def _set(self, state):
        self.state = state
        self.engine.publish_status()


class DirectLink(HostLink):
    """An enabled Direct alias resolves by device ID, then dials with its stored certificate pin."""
    def __init__(self, alias, engine):
        super().__init__(alias, engine)
        self.dialing = False

    def connect(self):
        if self.stopped or self.dialing or self.session:
            return
        peer = self.engine.direct_peers.by_id(self.alias[7:])
        if not peer:
            return
        incoming = next((s for s in self.engine.sessions if s.direct_peer and s.peer
                         and s.direct_peer.id == peer.id), None)
        if incoming:
            # It called first, so there's nothing to do until it leaves (`caller_left`).
            self.backoff = 1.0
            self._set(("live", incoming.peer.name))
            return
        self.dialing = True
        self._set(("connecting", ""))

        def dial():
            stream, state = None, None
            try:
                nearby = None
                if self.engine.discovery:
                    self.engine.discovery.look()
                    nearby = self.engine.discovery.find(peer.id)
                    if not nearby and self.backoff > 1:
                        time.sleep(1)  # Its known addresses didn't work, so give it a moment to answer with new ones.
                        nearby = self.engine.discovery.find(peer.id)
                stream = direct.DirectTunnel.connect(self.engine.direct_server.identity, peer, nearby)
            except direct.HostKeyChanged:
                state = ("host-key-changed", "")
            except direct.NeedsKeyAuth:
                state = ("direct-unpaired", peer.name)
            except (OSError, ValueError):
                state = ("offline", time.time() + self.backoff)
            self.engine.post(lambda: self._connected(peer, stream, state))

        threading.Thread(target=dial, daemon=True, name="clipbubble-direct-dial").start()

    def _connected(self, peer, stream, state):
        self.dialing = False
        if self.stopped:
            if stream:
                stream.close()
            return
        if stream:
            self.session = Session(None, None, self.engine, stream, peer)
            self.session.link = self
            self.engine.begin(self.session)
        else:
            self._set(state)
            self._retry()

    def caller_left(self):
        if not self.stopped and not self.dialing and not self.session:
            if self.timer:
                self.timer.cancel()
            self.backoff = 1.0
            self._retry()

    def session_ended(self, s):
        if self.session is s:
            self.session = None
            if not self.stopped:
                self._set(("offline", time.time() + self.backoff))
                self._retry()


class Session:
    """One peer. Reads frames on a thread, writes on another with control frames ahead of file chunks."""

    def __init__(self, rfd, wfd, engine, stream=None, direct_peer=None):
        self.rfd, self.wfd = rfd, wfd
        self.engine = engine
        self.stream, self.direct_peer = stream, direct_peer
        self.link = None
        self.on_close = lambda: None
        self.peer = None
        self.offset = 0.0
        self.summarized = False
        self.known = {}
        # Items the peer has bytes for that haven't come over yet, with their blob sizes, for Get and Send to.
        self.offered = {}
        # Items sent to the peer with bytes on this link: the only ones it may fetch. `known` won't do, since the
        # peer's summary fills it.
        self.fetchable = set()
        # Stamps from the first reconcile still to be sent, and how many bytes of frames wait for the writer.
        self.owed = collections.deque()
        self.waiting = 0
        self.reader = sync.FrameReader()
        self.downloads = {}
        self.pending = collections.deque()
        self.cv = threading.Condition()
        self.control = collections.deque()
        self.uploads = collections.deque()
        self.closed = False

    def start(self, hello, summary):
        threading.Thread(target=self._read, daemon=True, name="clipbubble-read").start()
        threading.Thread(target=self._write, daemon=True, name="clipbubble-write").start()
        self.send((sync.HELLO, hello))
        self.send((sync.SUMMARY, summary))

    def _read(self):
        while True:
            try:
                data = self.stream.recv(65536) if self.stream else os.read(self.rfd, 65536)
            except OSError:
                data = b""
            if not data:
                self.engine.post(self.close)
                if self.rfd != self.wfd:
                    os.close(self.rfd)
                return
            self.engine.post(lambda d=data: self._feed(d))

    def _feed(self, data):
        if self.closed:
            return
        try:
            frames = self.reader.feed(data)
        except sync.Malformed:
            log(f"dropped {self.peer.name if self.peer else 'peer'}: malformed frame")
            self.close()
            return
        self.engine.handle_all(frames, self)

    def send(self, frame, more=False):
        data = sync.encode(frame)
        with self.cv:
            self.control.append(data)
            self.waiting += len(data)
            if not more or self.waiting >= sync.CHUNK_SIZE:
                self.cv.notify()

    def flush(self):
        with self.cv:
            self.cv.notify()

    def _next(self):
        with self.cv:
            while True:
                if self.closed:
                    return None
                if self.control:
                    # Small frames go out together: waking up and writing for each is most of the work in a long history.
                    out, size = [], 0
                    while self.control and size < sync.CHUNK_SIZE:
                        out.append(self.control.popleft())
                        size += len(out[-1])
                    before, self.waiting = self.waiting, self.waiting - size
                    if self.owed and before >= OWED_AHEAD // 2 > self.waiting:
                        self.engine.post(lambda: self.engine.send_owed(self))
                    return b"".join(out)
                if self.uploads:
                    u = self.uploads[0]
                    frame = u.next_chunk()
                    if frame is None or u.done:
                        self.uploads.popleft()
                        u.f.close()
                    if frame is None:
                        return sync.encode((sync.CANCEL, u.hash))
                    return sync.encode(frame)
                self.cv.wait()

    def _write(self):
        try:
            while (data := self._next()) is not None:
                if self.stream:
                    self.stream.sendall(data)
                else:
                    view = memoryview(data)
                    while view:
                        n = os.write(self.wfd, view)
                        view = view[n:]
        except OSError:
            self.engine.post(self.close)
            with self.cv:
                self.cv.wait_for(lambda: self.closed)
        finally:
            if not self.stream:
                os.close(self.wfd)

    def upload(self, h, index, path, offset):
        try:
            u = Upload(h, index, path, offset)
        except OSError:
            return False
        with self.cv:
            self.uploads.append(u)
            self.cv.notify()
        return True

    def cancel_upload(self, h):
        with self.cv:
            for u in self.uploads:
                if u.hash == h:
                    u.f.close()
            self.uploads = collections.deque(u for u in self.uploads if u.hash != h)

    def is_transferring(self, h):
        with self.cv:
            up = any(u.hash == h for u in self.uploads)
        return up or h in self.downloads or any(d.hash == h for d in self.pending)

    def transfers(self):
        name = self.peer.name if self.peer else "Device"
        out = {d.hash: Transfer(d.done_bytes, d.total, name, False) for d in list(self.downloads.values()) + list(self.pending)}
        with self.cv:
            for u in self.uploads:
                out[u.hash] = Transfer(u.offset, u.total, name, True)
        return out

    def download(self, d):
        if d.hash in self.downloads or any(p.hash == d.hash for p in self.pending):
            return
        if not self.downloads:
            self._begin(d)
        else:
            self.pending.append(d)

    def _begin(self, d):
        self.downloads[d.hash] = d
        self.send((sync.FETCH, (d.hash, d.index, d.received)))

    def cancel_download(self, h):
        self.pending = collections.deque(d for d in self.pending if d.hash != h)
        d = self.downloads.pop(h, None)
        if d:
            d.discard()
            self._start_next()

    def _start_next(self):
        if not self.downloads and self.pending:
            self._begin(self.pending.popleft())

    def chunk(self, h, index, offset, total, data):
        d = self.downloads.get(h)
        if not d or index != d.index or offset != d.received:
            return None
        step = d.write(data, total)
        if step == "more":
            return None
        if step == "failed":
            log(f"couldn't save a file from {d.source}")
            d.suspend()
            del self.downloads[h]
            self._start_next()
            return None
        if step == "next":
            self.send((sync.FETCH, (h, d.index, 0)))
            return None
        del self.downloads[h]
        self._start_next()
        return d

    def close(self):
        if self.closed:
            return
        # Wake the reader before the writer can close a shared fd: a socket gets shut down; an ssh pipe ends when
        # its link stops ssh.
        if self.stream:
            self.stream.close()
        else:
            try:
                with socket.fromfd(self.rfd, socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                    sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        with self.cv:
            self.closed = True
            for u in self.uploads:
                u.f.close()
            self.uploads.clear()
            self.owed.clear()
            self.cv.notify_all()
        # Partial files stay, so the next link resumes them from where this one stopped.
        for d in self.downloads.values():
            d.suspend()
        self.downloads.clear()
        self.engine.ended(self)
        self.on_close()


class Upload:
    def __init__(self, h, index, path, offset):
        self.hash, self.index = h, index
        self.f = open(path, "rb")
        try:
            self.total = os.fstat(self.f.fileno()).st_size
            if not 0 <= offset <= self.total:
                raise OSError("bad offset")
            self.f.seek(offset)
        except BaseException:
            self.f.close()
            raise
        self.offset = offset
        self.sent_empty = False

    @property
    def done(self):
        return self.offset >= self.total and (self.total > 0 or self.sent_empty)

    def next_chunk(self):
        n = min(sync.CHUNK_SIZE, self.total - self.offset)
        data = self.f.read(n) if n > 0 else b""
        if len(data) != n:
            return None
        frame = (CHUNK, (self.hash, self.index, self.offset, self.total, data))
        self.offset += n
        if n == 0:
            self.sent_empty = True
        return frame


class Transfer(collections.namedtuple("Transfer", "done total peer sending")):
    @property
    def fraction(self):
        return min(1.0, self.done / self.total) if self.total > 0 else 0.0


class Download:
    def __init__(self, h, kind, names, shas, sizes, source, apply):
        self.hash, self.kind, self.names, self.shas, self.sizes = h, kind, names, shas, sizes
        self.source, self.apply = source, apply
        self.index = 0
        self.received = 0
        self.paths = []
        # A file was already here from a moment ago, so this is the same file coming back: it doesn't go on the clipboard.
        self.bounced = False
        self.f = None
        # A partial first file from a link that dropped: carry on from its end.
        try:
            size = self.temp.stat().st_size
            if size <= (sizes[0] if sizes else 0):
                self.received = size
        except OSError:
            pass

    @property
    def total(self):
        return sum(self.sizes)

    @property
    def done_bytes(self):
        return sum(self.sizes[:self.index]) + self.received

    @property
    def temp(self):
        return DIR / "incoming" / f"{sha(self.hash)}-{self.index}"

    def write(self, data, total):
        if self.index >= len(self.names) or self.received + len(data) > total:
            return "failed"
        if self.f is None:
            self.temp.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(self.temp, os.O_RDWR | os.O_CREAT, 0o600)
            self.f = os.fdopen(fd, "r+b")
            self.f.truncate(self.received)
            self.f.seek(self.received)
        self.f.write(data)
        self.received += len(data)
        if self.received != total:
            return "more"
        self.f.close()
        self.f = None
        dest = self._place()
        if dest is None:
            return "failed"
        self.paths.append(dest)
        self.index += 1
        self.received = 0
        return "next" if self.index < len(self.names) else "done"

    def _place(self):
        if self.kind == "image":
            got = sha(self.temp.read_bytes())
            want = self.shas[self.index] if self.index < len(self.shas) else ""
            if want and got != want:
                self.temp.unlink(missing_ok=True)
                return None
            dest = IMAGES / (got + ".png")
            os.replace(self.temp, dest)
            return str(dest)
        folder = received_folder(self.source)
        folder.mkdir(parents=True, exist_ok=True)
        name = safe_file_name(self.names[self.index])
        # The same bytes under the same name are already here: keep that one copy instead of saving another.
        same = same_file(self.temp, name, folder)
        if same:
            self.temp.unlink(missing_ok=True)
            # Saved moments ago, it's bouncing back (two Macs pass each clipboard write on through Universal Clipboard),
            # so putting it on the clipboard again would send it round once more.
            try:
                if time.time() - same.stat().st_mtime < 60:
                    self.bounced = True
            except OSError:
                pass
            return str(same)
        dest = unique_path(folder, name)
        shutil.move(str(self.temp), dest)
        return str(dest)

    def suspend(self):
        if self.f:
            self.f.close()
            self.f = None

    def discard(self):
        self.suspend()
        self.temp.unlink(missing_ok=True)


def ssh_hosts():
    """Host aliases from ~/.ssh/config and the files it includes, skipping patterns."""
    import glob
    ssh = Path.home() / ".ssh"
    seen, visited = [], set()

    def read(path):
        if path in visited:
            return
        visited.add(path)
        try:
            text = Path(path).read_text()
        except (OSError, UnicodeDecodeError):
            return
        for line in text.splitlines():
            parts = line.replace("=", " ").split()
            if not parts:
                continue
            key = parts[0].lower()
            if key == "host":
                for h in parts[1:]:
                    if not any(c in h for c in "*?") and not h.startswith("!") and h not in seen:
                        seen.append(h)
            elif key == "include":
                for pattern in parts[1:]:
                    p = os.path.expanduser(pattern)
                    for f in sorted(glob.glob(p if p.startswith("/") else str(ssh / p))):
                        read(f)

    read(str(ssh / "config"))
    return seen


# Network trouble that often clears by itself, so it keeps retrying soon. Everything else waits for a person.
TRANSIENT = {"offline", "unresolved", "refused", "connecting"}


def classify(err, windows=False):
    """Why ssh ended, from what it printed, in the order a connection goes: finding the host, reaching its SSH server,
    checking its identity, logging in, then finding ClipBubble. None means it just dropped or timed out. Nothing here
    turns host checking off or replaces a trusted key."""
    if "CLIPBUBBLE_NOT_INSTALLED" in err or (windows and "cannot find the path" in err):
        return ("not-installed", "")
    if "CLIPBUBBLE_NOT_RUNNING" in err:
        return ("not-running", "")
    if "REMOTE HOST IDENTIFICATION HAS CHANGED" in err or ("Host key for" in err and "has changed" in err):
        return ("host-key-changed", "")
    if "Host key verification failed" in err or "host key is known" in err:
        return ("unknown-host", "")
    if "Permission denied" in err or "Too many authentication failures" in err:
        # OpenSSH says "you@host: Permission denied (publickey)."
        line = next((x for x in err.splitlines() if "Permission denied" in x), "")
        who = line.split(": Permission denied")[0] if ": Permission denied" in line else ""
        return ("needs-key", who if "@" in who and " " not in who and len(who) < 200 else "")
    if "Could not resolve hostname" in err or "Name or service not known" in err or "nodename nor servname" in err:
        return ("unresolved", "")
    if "Connection refused" in err:
        return ("refused", "")
    return None


def state_text(state):
    kind, arg = state
    if kind == "live":
        return f"Linked with {arg}"
    if kind == "offline":
        s = max(0, int(arg - time.time())) if arg else 0
        return f"Offline, retrying in {s} s" if 0 < s < 60 else f"Offline, retrying in {s // 60} min" if s else "Offline"
    if kind == "needs-key":
        return f"{arg} wasn't let in. Check the user name, or link it again" if arg \
            else "Wasn't let in. Link it again, or add this computer's key there"
    return {"connecting": "Connecting…",
            "direct-unpaired": f"{arg} revoked this device. Pair it again",
            "unresolved": "Can't find it on this network. Check the name, or that it's on",
            "refused": "It's not accepting connections. Turn on Remote Login or SSH there",
            "unknown-host": "Not trusted yet. Check its identity to trust it",
            "host-key-changed": "Its identity changed. Don't trust it unless you reinstalled it, then link it again",
            "not-installed": "ClipBubble isn't installed there", "not-running": "ClipBubble isn't running there",
            "version": f"Update needed (it has {arg})"}.get(kind, kind)


def relay():
    """clipbubble --peer, run by ssh here: pipes ssh's stdio to the running app, starting it if needed."""
    import sys
    path = store.socket_path()

    def dial():
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.connect(path)
            return s
        except OSError:
            s.close()
            return None

    s = dial()
    if s is None:
        try:
            started = subprocess.run(["systemctl", "--user", "start", "clipbubble.service"], capture_output=True).returncode == 0
        except OSError:
            started = False
        if not started:  # no systemd here: start the app on its own
            subprocess.Popen([sys.executable, "-m", "clipbubble"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
        for _ in range(40):
            time.sleep(0.25)
            s = dial()
            if s:
                break
    if s is None:
        sys.stderr.write("CLIPBUBBLE_NOT_RUNNING\n")
        sys.exit(3)

    def pump(src, dst, after):
        while True:
            try:
                d = os.read(src, 65536)
            except OSError:
                d = b""
            if not d:
                break
            try:
                view = memoryview(d)
                while view:
                    view = view[os.write(dst, view):]
            except OSError:
                break
        after()

    t = threading.Thread(target=pump, args=(0, s.fileno(), lambda: s.shutdown(socket.SHUT_WR)), daemon=True)
    t.start()
    pump(s.fileno(), 1, lambda: None)
    os._exit(0)
