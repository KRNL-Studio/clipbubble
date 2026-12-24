"""ClipBubble Pro for desktop, as on the Mac (Sources/Pro.swift): one purchase through Dodo Payments, unlocked here
with its license key. Free shows the last 24 hours and links one other device; Pro shows everything kept and links any
number."""
import json
import os
import threading
import time
from pathlib import Path

from . import store
from .filecache import Cached

# Store settings, all in one place.
PRICE = "$5"
# Dodo's public license endpoints. They need no API key, so none ships in the app.
# Test-mode keys work against https://test.dodopayments.com instead.
API_BASE = "https://live.dodopayments.com"
CHECKOUT_URL = "https://clipbubble.krnl.studio/#pricing"
PRODUCT_ID = "pdt_0NuZLQFARjCtfJBiEoBBY"
TIMEOUT = 15
REVALIDATE_EVERY = 24 * 3600

FREE_HOURS = 24
FREE_DEVICES = 1


def can_link(device, linked, pro):
    """Fine on Pro, for a device that's already linked (linking it again), or while under the free limit."""
    return pro or device in linked or len(linked) < FREE_DEVICES


def limit_message(here):
    return f"{here} already has a linked device. Manage its links in ClipBubble settings on that computer."


# Devices

def linked_devices(direct_ids=(), peer_aliases=(), hosts=(), keys=()):
    """One entry per device, however it was linked: Direct Sync, a computer added over SSH, a host from ~/.ssh/config
    that's switched on, or a phone or computer that linked to this one over SSH."""
    out = {"direct:" + d.lower() for d in direct_ids}
    out |= {"ssh:" + a for a in peer_aliases}
    out |= {"ssh:" + h for h in hosts if not h.startswith("direct:")}
    out |= {key_id(k) for k in keys}
    return out


def key_id(key):
    return "key:" + key.split(" ")[-1]


def current_linked():
    from . import direct, pairing, peers
    return linked_devices([p.id for p in direct.DirectPeers(store.DIR).all()],
                          [p["alias"] for p in peers._ssh_peers()],
                          store.Prefs.get("sync.hosts", []), [k for _n, k in pairing.phones()])


def may_link(device):
    return can_link(device, current_linked(), is_pro())


def may_link_another():
    return is_pro() or len(current_linked()) < FREE_DEVICES


# Dodo license keys

def http_post(url, body, timeout=TIMEOUT):
    """(status, bytes). Raises OSError when there's no answer at all."""
    import urllib.error  # Here because they take longer to load than an agent's whole first question.
    import urllib.request
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


# What Dodo said. OFFLINE covers timeouts, server errors and anything else that isn't an answer about the key.
ACTIVATED, VALID, INVALID, DEACTIVATED, REFUSED, OFFLINE = "activated", "valid", "invalid", "deactivated", "refused", "offline"


def _send(post, base, path, body):
    try:
        status, data = post(f"{base.rstrip('/')}/licenses/{path}", body)
    except (OSError, ValueError):
        return None, None
    try:
        return status, json.loads(data or b"null")
    except ValueError:
        return status, None


def activate(post, key, name, base=API_BASE):
    """(ACTIVATED, instance id) or (REFUSED, why) or (OFFLINE, None)."""
    status, json_ = _send(post, base, "activate", {"license_key": key, "name": name})
    if status in (200, 201):
        instance = json_.get("id") if isinstance(json_, dict) else None
        if not isinstance(instance, str) or not instance:
            return OFFLINE, None
        product = json_.get("product")
        if not isinstance(product, dict) or product.get("product_id") != PRODUCT_ID:
            deactivate(post, key, instance, base)
            return REFUSED, "Use the license key from your ClipBubble Pro receipt."
        return ACTIVATED, instance
    if status == 403:
        return REFUSED, "This license key isn't active. If you just bought it, wait a minute and try again."
    if status == 404:
        return REFUSED, "That license key wasn't found. Check it against the one in your receipt email."
    if status == 422:
        return REFUSED, "This key couldn't be activated. Check your ClipBubble Pro receipt and try again."
    return OFFLINE, None


def validate(post, key, instance, base=API_BASE):
    """Only a clear answer about the key changes anything: valid, not valid, or no such key."""
    status, json_ = _send(post, base, "validate", {"license_key": key, "license_key_instance_id": instance})
    if status == 200 and isinstance(json_, dict) and isinstance(json_.get("valid"), bool):
        return VALID if json_["valid"] else INVALID
    if status in (403, 404):
        return INVALID
    return OFFLINE


def deactivate(post, key, instance, base=API_BASE):
    """403 and 404 mean this activation is already gone, which is what was wanted."""
    status, _ = _send(post, base, "deactivate", {"license_key": key, "license_key_instance_id": instance})
    return DEACTIVATED if status is not None and (200 <= status < 300 or status in (403, 404)) else OFFLINE


def clean(typed):
    """Keys pasted from an email often carry spaces or a line break."""
    return (typed or "").strip().strip("\"'").strip()


def apply(record, answer, at, key=None, instance=None):
    """The state machine: what each answer does to what's saved. Being offline never takes Pro away."""
    r = dict(record)
    if answer == ACTIVATED:
        r.update(key=key or r.get("key"), instance=instance, valid=True, checked=at, attempted=at)
    elif answer == VALID:
        r.update(valid=True, checked=at, attempted=at)
    elif answer == INVALID:
        r.update(valid=False, checked=at, attempted=at)
    elif answer == DEACTIVATED:
        for k in ("key", "instance", "checked", "attempted"):
            r.pop(k, None)
        r["valid"] = False
    elif answer == OFFLINE:
        r["attempted"] = at
    return r


def licensed(record):
    return bool(record.get("key") and record.get("instance") and record.get("valid") is True)


def due(record, now):
    """Checked on launch, then once a day. An unanswered try waits an hour before the next."""
    if not (record.get("key") and record.get("instance")):
        return False
    if record.get("attempted") and now - record["attempted"] < 3600:
        return False
    return not record.get("checked") or now - record["checked"] >= REVALIDATE_EVERY


# What's saved

def vault_path():
    """A file only this user can read, in the config folder (or CLIPBUBBLE_HOME for tests and second instances)."""
    if os.environ.get("CLIPBUBBLE_HOME"):
        return Path(os.environ["CLIPBUBBLE_HOME"]) / "pro.json"
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "clipbubble" / "pro.json"


def _read(path):
    try:
        data = json.loads(Path(path).read_text())
        if not isinstance(data, dict):
            return {}
        if any(field in data and not isinstance(data[field], str) for field in ("key", "instance")):
            return {}
        if any(field in data and not isinstance(data[field], (int, float)) for field in ("checked", "attempted")):
            return {}
        return data
    except (OSError, ValueError):
        return {}


def _write(path, record):
    import tempfile
    path = Path(path)
    tmp = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
            tmp = Path(f.name)
            json.dump(record, f)
        os.replace(tmp, path)
        return True
    except OSError:
        if tmp is not None:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
        return False


class Pro:
    """Pro for this computer: keeps the license checked and says when Pro changes.
    activate, validate, deactivate and recheck talk to the network: call them off the UI thread."""

    def __init__(self, path=None, post=None, base=API_BASE, now=time.time, name=None, forced=None):
        self.path = Path(path or vault_path())
        self.post = post or http_post
        self.base = base
        self.now = now
        self.name = name or (lambda: os.environ.get("CLIPBUBBLE_DEVICE_NAME") or os.uname().nodename)
        self.forced = forced
        self.lock = threading.RLock()
        self._file = Cached(_read)
        self.record = self._file.get(self.path)
        self.is_pro = False
        self.on_change = []
        self._thread = None

    def status_text(self):
        return "Pro" if self.is_pro else "Free"

    def bootstrap(self):
        with self.lock:
            self._publish()
        return self

    def reload(self):
        """Notice a key changed by another process, such as --license on a headless host."""
        with self.lock:
            latest = self._file.get(self.path)
            if latest != self.record:
                self.record = latest
                self._publish()

    def _publish(self):
        on = licensed(self.record) if self.forced is None else self.forced
        changed = on != self.is_pro
        self.is_pro = on
        if changed:
            for f in list(self.on_change):
                f()

    def _apply(self, answer, key=None, instance=None):
        with self.lock:
            nxt = apply(self.record, answer, self.now(), key, instance)
            if nxt == self.record:
                return True
            saved = _write(self.path, nxt)
            self._file.forget()
            if not saved and answer == ACTIVATED:
                return False
            self.record = nxt
            self._publish()
            return saved

    def activate(self, typed):
        """(ok, what to tell the person)."""
        key = clean(typed)
        if not key:
            return False, "Paste the license key from your receipt email."
        answer, detail = activate(self.post, key, self.name(), self.base)
        if answer == ACTIVATED:
            if not self._apply(answer, key=key, instance=detail):
                deactivate(self.post, key, detail, self.base)
                return False, "Couldn't save your key. Check access to the ClipBubble config folder and try again."
            return True, "Pro is on. Thank you for supporting ClipBubble!"
        if answer == REFUSED:
            return False, detail
        return False, "Couldn't reach the license server. Check your connection and try again."

    def validate(self, force=False):
        with self.lock:
            key, instance = self.record.get("key"), self.record.get("instance")
            if not (key and instance) or not (force or due(self.record, self.now())):
                return None
        answer = validate(self.post, key, instance, self.base)
        with self.lock:
            self.reload()
            if (key, instance) != (self.record.get("key"), self.record.get("instance")):
                return None
            self._apply(answer)
        return answer

    def recheck(self):
        """Restore / check again: asks Dodo about the saved key and says what it found."""
        if not self.record.get("key"):
            return "Enter your license key, then choose Activate."
        answer = self.validate(force=True)
        if answer == VALID:
            return "Your license is active on this computer."
        if answer == INVALID:
            return "This license key is no longer active on this computer."
        return "Couldn't reach the license server. Your access is unchanged. ClipBubble will check again later."

    def deactivate(self):
        """Removes this computer's activation without affecting the others."""
        key, instance = self.record.get("key"), self.record.get("instance")
        if not (key and instance):
            return True, ""
        answer = deactivate(self.post, key, instance, self.base)
        with self.lock:
            if (key, instance) != (self.record.get("key"), self.record.get("instance")):
                return False, "The license changed. Check the current key."
            if not self._apply(answer):
                return False, "Couldn't update the license file. Check access to the ClipBubble config folder."
        if answer == DEACTIVATED:
            return True, "Deactivated on this computer. Your other devices are unchanged."
        return False, "Couldn't reach the license server, so the key is still active here. Try again in a moment."

    def start(self):
        """Checks the key now, then once a day, on a background thread."""
        if self._thread:
            return

        def run():
            self.validate()
            while True:
                time.sleep(3600)
                self.validate()
        self._thread = threading.Thread(target=run, daemon=True, name="clipbubble-license")
        self._thread.start()


_shared = None


def shared():
    global _shared
    if _shared is None:
        _shared = Pro()
    return _shared


def is_pro():
    return bool(_shared and _shared.is_pro)


def since_hours():
    """How far back the history reaches: None is everything kept."""
    return None if is_pro() else FREE_HOURS


def command(args):
    """Manage Pro without a desktop. Never accept a key on the command line or echo it."""
    p = shared()
    if not args or args == ["status"]:
        print("ClipBubble Pro active" if p.is_pro else "ClipBubble Free")
        return 0
    if args == ["activate"]:
        if p.is_pro:
            print("ClipBubble Pro is already active on this computer.")
            return 0
        import getpass
        try:
            key = getpass.getpass("ClipBubble Pro license key: ")
        except EOFError:
            raise ValueError("No license key entered.") from None
        ok, message = p.activate(key)
    elif args == ["deactivate"]:
        ok, message = p.deactivate()
        message = message or "No license is active on this computer."
    elif args == ["check"]:
        answer = p.validate(force=True)
        ok = answer == VALID
        message = {VALID: "ClipBubble Pro is active.", INVALID: "This license is no longer active.",
                   OFFLINE: "Could not reach Dodo Payments. Your access is unchanged."}.get(
                       answer, "No license to check. Run clipbubble --license activate.")
    else:
        raise ValueError("Usage: clipbubble --license [status|activate|check|deactivate]")
    print(message)
    return 0 if ok else 1


def install():
    """At launch, before anything writes: settles the tier and puts the device limit on every way of linking."""
    from . import direct, pairing
    p = shared().bootstrap()
    direct.may_link = lambda device: may_link("direct:" + device.lower())
    pairing.may_link = lambda key: may_link(key_id(key))
    return p
