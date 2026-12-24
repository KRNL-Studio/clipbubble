"""Small files the app asks about all the time, and waiting for them to change without waking up to look."""
import os
import select
import time


class Cached:
    """What `read(path)` made of a file, read again only once the file is a different one. Every save here replaces the
    file, so its inode and time change with its contents."""

    def __init__(self, read):
        self.read = read
        self._held = None

    def get(self, path):
        path = str(path)
        try:
            st = os.stat(path)
            stamp = (path, st.st_ino, st.st_mtime_ns, st.st_size)
        except FileNotFoundError:
            stamp = (path,)
        except OSError:
            stamp = None
        held = self._held
        if stamp and held and held[0] == stamp:
            return held[1]
        value = self.read(path)
        self._held = (stamp, value)  # Stamped before reading, so a change during the read is noticed next time.
        return value

    def forget(self):
        self._held = None


class Changes:
    """Tells when anything in these folders changes, through inotify. Where that isn't to be had (not Linux, or the
    desktop has used up its instances), `wait` looks once a second instead."""
    MODIFY, CLOSE_WRITE, MOVED_FROM, MOVED_TO, CREATE, DELETE = 2, 8, 64, 128, 256, 512

    def __init__(self, folders):
        self.fd = None
        fd = -1
        try:
            import ctypes
            libc = ctypes.CDLL(None, use_errno=True)
            fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
            if fd < 0:
                return
            mask = self.MODIFY | self.CLOSE_WRITE | self.MOVED_FROM | self.MOVED_TO | self.CREATE | self.DELETE
            if all([libc.inotify_add_watch(fd, os.fsencode(str(f)), mask) >= 0 for f in folders]):
                self.fd, fd = fd, -1
        except (ImportError, OSError, AttributeError):
            pass
        finally:
            if fd >= 0:
                os.close(fd)

    def seen(self):
        """Whether anything changed since the last look."""
        if self.fd is None:
            return True
        any_ = False
        try:
            while os.read(self.fd, 65536):
                any_ = True
        except BlockingIOError:
            pass
        return any_

    def wait(self, seconds):
        if self.fd is None:
            time.sleep(1)
            return True
        poll = select.poll()
        poll.register(self.fd, select.POLLIN)
        poll.poll(seconds * 1000)
        return self.seen()

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None
