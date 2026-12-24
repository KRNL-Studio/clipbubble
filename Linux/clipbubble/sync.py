"""The device-sync model and wire format shared with the Mac and Windows apps (docs/sync-protocol.md)."""
import math
import struct
from typing import NamedTuple, Tuple

PROTO = 1
MAX_FRAME = 4 << 20
MAX_TEXT = 2_000_000  # the longest text that goes in the history, well inside a frame
CHUNK_SIZE = 256 << 10
AUTO_FETCH_LIMIT = 25 << 20


class Malformed(Exception):
    pass


# Tuples, since a history has tens of thousands of stamps and every link reads them all.
class Stamp(NamedTuple):
    hash: str
    time: float
    deleted: bool

    def beats(self, other):
        """Later wins. On a tie a delete wins, so taking something back never loses to a race."""
        if other is None:
            return True
        return self.time > other.time or (self.time == other.time and self.deleted and not other.deleted)


class Blob(NamedTuple):
    name: str
    size: int
    sha: str


class Entry(NamedTuple):
    hash: str
    time: float
    kind: str
    text: str
    source: str
    origin: str
    blobs: Tuple[Blob, ...] = ()

    @property
    def stamp(self):
        return Stamp(self.hash, self.time, False)

    @property
    def size(self):
        return sum(b.size for b in self.blobs)


class Hello(NamedTuple):
    proto: int
    device: str
    name: str
    os: str
    version: str
    clock: float

    @property
    def reads_devices(self):
        """Whether the peer reads device frames. Earlier versions close the link on a frame type they don't know.
        A build without a release number (a dev or test build) runs this code, so it does."""
        parts = self.version.split(".")
        if not all(p.isascii() and p.isdigit() for p in parts):
            return True
        return [int(p) for p in parts] >= [1, 6, 2]


# Frames are (name, fields...) tuples, with the same names as the Swift enum.
HELLO, SUMMARY, PUT, TOMBSTONE, FETCH, CHUNK, CANCEL, APPLIED, PING, PONG, OFFER, DEVICE = range(1, 13)
NAMES = {1: "hello", 2: "summary", 3: "put", 4: "tombstone", 5: "fetch", 6: "chunk",
         7: "cancel", 8: "applied", 9: "ping", 10: "pong", 11: "offer", 12: "device"}


def is_bulk(frame):
    return frame[0] == CHUNK


_U32 = struct.Struct(">I")
_MARK = struct.Struct(">dB")  # a stamp's time and whether it's a delete


class _W:
    def __init__(self):
        self.parts = [b""]  # the frame's length goes here

    def u8(self, v): self.parts.append(bytes((v,)))
    def u32(self, v): self.parts.append(_U32.pack(v))
    def i64(self, v): self.parts.append(struct.pack(">q", v))
    def f64(self, v): self.parts.append(struct.pack(">d", v))

    def bytes(self, b):
        self.parts += (_U32.pack(len(b)), b)

    def str(self, s): self.bytes(s.encode("utf-8"))

    def stamp(self, s):
        h = s.hash.encode("utf-8")
        self.parts += (_U32.pack(len(h)), h, _MARK.pack(s.time, 1 if s.deleted else 0))

    def frame(self):
        self.parts[0] = _U32.pack(sum(map(len, self.parts)))
        return b"".join(self.parts)


def encode(frame):
    """frame is (code, payload): hello Hello, summary [Stamp], put Entry, tombstone Stamp,
    fetch (hash, index, offset), chunk (hash, index, offset, total, data), cancel/applied/offer hash, ping/pong float,
    device (id, name, os)."""
    code, p = frame
    w = _W()
    w.u8(code)
    if code == HELLO:
        w.u32(p.proto); w.str(p.device); w.str(p.name); w.str(p.os); w.str(p.version); w.f64(p.clock)
    elif code == SUMMARY:
        w.u32(len(p))
        for s in p:
            w.stamp(s)
    elif code == PUT:
        w.str(p.hash); w.f64(p.time); w.str(p.kind); w.str(p.text); w.str(p.source); w.str(p.origin)
        w.u32(len(p.blobs))
        for b in p.blobs:
            w.str(b.name); w.i64(b.size); w.str(b.sha)
    elif code == TOMBSTONE:
        w.stamp(p)
    elif code == FETCH:
        w.str(p[0]); w.u32(p[1]); w.i64(p[2])
    elif code == CHUNK:
        w.str(p[0]); w.u32(p[1]); w.i64(p[2]); w.i64(p[3]); w.bytes(p[4])
    elif code in (CANCEL, APPLIED, OFFER):
        w.str(p)
    elif code in (PING, PONG):
        w.f64(p)
    elif code == DEVICE:
        w.str(p[0]); w.str(p[1]); w.str(p[2])
    else:
        raise ValueError(code)
    return w.frame()


class _R:
    def __init__(self, data):
        self.d = memoryview(data)
        self.at = 0

    @property
    def remaining(self):
        return len(self.d) - self.at

    def take(self, n):
        if n < 0 or n > self.remaining:
            raise Malformed()
        b = self.d[self.at:self.at + n]
        self.at += n
        return b

    def u8(self): return self.take(1)[0]
    def u32(self): return _U32.unpack(self.take(4))[0]
    def i64(self): return struct.unpack(">q", self.take(8))[0]

    def f64(self):
        v = struct.unpack(">d", self.take(8))[0]
        if not math.isfinite(v):
            raise Malformed()
        return v

    def bytes(self): return bytes(self.take(self.u32()))

    def str(self):
        try:
            return self.bytes().decode("utf-8")
        except UnicodeDecodeError:
            raise Malformed()

    def stamps(self, n):
        """`n` stamps in a row, read in place: a summary holds one for every item of the week."""
        d, at, out = self.d, self.at, []
        try:
            for _ in range(n):
                start = at + 4
                at = start + _U32.unpack_from(d, at)[0]
                t, gone = _MARK.unpack_from(d, at)
                if gone > 1 or not math.isfinite(t):
                    raise Malformed()
                out.append(Stamp(str(d[start:at], "utf-8"), t, gone == 1))
                at += 9
        except (struct.error, UnicodeDecodeError):
            raise Malformed()
        self.at = at
        return out


def decode(body):
    """Parses one frame body (type byte onward). Anything malformed raises, and the link closes."""
    r = _R(body)
    code = r.u8()
    if code == HELLO:
        p = Hello(r.u32(), r.str(), r.str(), r.str(), r.str(), r.f64())
    elif code == SUMMARY:
        n = r.u32()
        if n > r.remaining // 13:
            raise Malformed()
        p = r.stamps(n)
    elif code == PUT:
        h, t, kind, text, source, origin = r.str(), r.f64(), r.str(), r.str(), r.str(), r.str()
        n = r.u32()
        if n > r.remaining // 16:
            raise Malformed()
        blobs = tuple(Blob(r.str(), r.i64(), r.str()) for _ in range(n))
        if kind not in ("text", "image", "file") or any(b.size < 0 for b in blobs):
            raise Malformed()
        p = Entry(h, t, kind, text, source, origin, blobs)
    elif code == TOMBSTONE:
        p = r.stamps(1)[0]
    elif code == FETCH:
        p = (r.str(), r.u32(), r.i64())
    elif code == CHUNK:
        p = (r.str(), r.u32(), r.i64(), r.i64(), r.bytes())
    elif code in (CANCEL, APPLIED, OFFER):
        p = r.str()
    elif code in (PING, PONG):
        p = r.f64()
    elif code == DEVICE:
        p = (r.str(), r.str(), r.str())
    else:
        raise Malformed()
    if r.remaining:
        raise Malformed()
    return (code, p)


class FrameReader:
    """Splits a byte stream into frames. Rejects an oversized length before buffering it."""

    def __init__(self):
        self.buf = bytearray()

    def feed(self, data):
        buf, out, at = self.buf, [], 0
        buf += data
        while len(buf) - at >= 4:
            n = _U32.unpack_from(buf, at)[0]
            if n == 0 or n > MAX_FRAME:
                raise Malformed("frame length")
            end = at + 4 + n
            if len(buf) < end:
                break
            out.append(decode(bytes(memoryview(buf)[at + 4:end])))
            at = end
        if at:
            del buf[:at]
        return out


def merge(local, has_row, incoming):
    """What an incoming event does here: 'ignore', 'insert', 'bump' or 'delete'."""
    if not incoming.beats(local):
        return "ignore"
    if incoming.deleted:
        return "delete"
    return "bump" if has_row else "insert"


def reconcile(local, remote):
    """The local stamps that beat the peer's: what this side sends after reading the peer's summary."""
    theirs = {}
    for s in remote:
        if s.beats(theirs.get(s.hash)):
            theirs[s.hash] = s
    # Most are the same on both sides, and comparing is quicker than asking which wins.
    return [s for s in local if (other := theirs.get(s.hash)) != s and s.beats(other)]
