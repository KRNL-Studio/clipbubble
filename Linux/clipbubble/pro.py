"""ClipBubble Pro for desktop, as on the Mac (Sources/Pro.swift): one purchase through Dodo Payments, unlocked here
with its license key. Free shows the last 24 hours and links one other device; Pro shows everything kept and links any
number. Whoever used ClipBubble before Pro existed keeps Pro for free, as an early supporter."""
import json
import os
import sqlite3
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

from . import store

# Store settings, all in one place.
PRICE = "$4.99"
# Dodo's public license endpoints. They need no API key, so none ships in the app.
# Test-mode keys work against https://test.dodopayments.com instead.
API_BASE = "https://live.dodopayments.com"
# TODO(dodo): put the real product's checkout link here.
CHECKOUT_URL = "https://checkout.dodopayments.com/buy/PRODUCT_ID"
ACTIVATIONS_PER_KEY = 3
TIMEOUT = 15
REVALIDATE_EVERY = 24 * 3600

FREE_HOURS = 24
FREE_DEVICES = 1
EARLY, FRESH = "early", "new"
MARKER = "pro.install"
# Settings only an earlier version writes, by the time it's been used.
LEGACY_KEYS = {"corner", "autoPaste", "mascot", "screenshotFolder"}


# Tiers

def resolve(override, early_supporter, licensed):
    """A forced tier wins; otherwise early supporters and anyone with a working key have Pro."""
    return override if override is not None else bool(early_supporter or licensed)


def can_link(device, linked, pro):
    """Fine on Pro, for a device that's already linked (linking it again), or while under the free limit."""
    return pro or device in linked or len(linked) < FREE_DEVICES


def override(env=None):
    """CLIPBUBBLE_PRO=1 or 0 forces Pro or free, for trying both."""
    value = (env if env is not None else os.environ).get("CLIPBUBBLE_PRO", "").lower()
    if value in ("1", "yes", "true", "pro"):
        return True
    if value in ("0", "no", "false", "free"):
        return False
    return None


def limit_message(here):
    return f"{here} is on free ClipBubble, which links one device. Unlink the one it has, or get ClipBubble Pro there."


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


# Early supporters

def decide(vault, marker, existing_install):
    """Decided once and kept in two places, pro.json and the settings: a record in either wins, and "new" wins if
    they disagree, so clearing one doesn't ask again."""
    if FRESH in (vault, marker):
        return FRESH
    if EARLY in (vault, marker):
        return EARLY
    return EARLY if existing_install() else FRESH


def existing_install(clips, settings):
    """What a copy from before Pro leaves: clips in the store, or its settings."""
    return clips > 0 or any(k in LEGACY_KEYS or k.startswith(("sync.", "save.")) for k in settings)


def stored_clips(path=None):
    """Every clip in the store, however old, without making a store that isn't there."""
    path = Path(path or store.DB_PATH)
    if not path.exists():
        return 0
    try:
        with sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=3) as c:
            return c.execute("SELECT count(*) FROM clips").fetchone()[0]
    except sqlite3.Error:
        return 0


def _existing():
    return existing_install(stored_clips(), list(store.Prefs.load()))


# Dodo license keys

def http_post(url, body, timeout=TIMEOUT):
    """(status, bytes). Raises OSError when there's no answer at all."""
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
        return (ACTIVATED, instance) if isinstance(instance, str) and instance else (OFFLINE, None)
    if status == 403:
        return REFUSED, "This license key isn't active. If you just bought it, wait a minute and try again."
    if status == 404:
        return REFUSED, "That license key wasn't found. Check it against the one in your receipt email."
    if status == 422:
        return REFUSED, (f"This key is already on {ACTIVATIONS_PER_KEY} computers. Deactivate it on one you don't use, "
                         "then try again.")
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
    return bool(record.get("key") and record.get("instance") and record.get("valid"))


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
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _write(path, record):
    path = Path(path)
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        tmp = path.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(record, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        return True
    except OSError:
        return False


class Pro:
    """Pro for this computer: decides early supporters, keeps the license checked, and says when Pro changes.
    activate, validate, deactivate and recheck talk to the network: call them off the UI thread."""

    def __init__(self, path=None, post=None, base=API_BASE, now=time.time, name=None, forced="env"):
        self.path = Path(path or vault_path())
        self.post = post or http_post
        self.base = base
        self.now = now
        self.name = name or (lambda: os.environ.get("CLIPBUBBLE_DEVICE_NAME") or os.uname().nodename)
        self.forced = override() if forced == "env" else forced
        self.lock = threading.RLock()
        self.record = _read(self.path)
        self.is_pro = False
        self.on_change = []
        self._thread = None

    @property
    def early_supporter(self):
        return self.record.get("install") == EARLY

    def status(self):
        if not self.is_pro:
            return "free"
        return "early" if self.forced is None and self.early_supporter and not licensed(self.record) else "pro"

    def status_text(self):
        return {"free": "Free", "pro": "Pro", "early": "Pro (early supporter)"}[self.status()]

    def bootstrap(self, prefs=store.Prefs, existing=_existing):
        """Before anything else at launch: settles early supporters while an earlier version's data is all there."""
        with self.lock:
            marker = prefs.get(MARKER)
            decision = decide(self.record.get("install"), marker, existing)
            if self.record.get("install") != decision:
                self.record["install"] = decision
                _write(self.path, self.record)
            if marker != decision:
                try:
                    prefs.set(MARKER, decision)
                except OSError:
                    pass
            self._publish()
        return self

    def _publish(self):
        on = resolve(self.forced, self.early_supporter, licensed(self.record))
        changed = on != self.is_pro
        self.is_pro = on
        if changed:
            for f in list(self.on_change):
                f()

    def _apply(self, answer, key=None, instance=None):
        with self.lock:
            nxt = apply(self.record, answer, self.now(), key, instance)
            if nxt != self.record:
                self.record = nxt
                _write(self.path, nxt)
                self._publish()

    def activate(self, typed):
        """(ok, what to tell the person)."""
        key = clean(typed)
        if not key:
            return False, "Paste the license key from your receipt email."
        answer, detail = activate(self.post, key, self.name(), self.base)
        self._apply(answer, key=key, instance=detail if answer == ACTIVATED else None)
        if answer == ACTIVATED:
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
        return "Couldn't reach the license server. Pro stays on; ClipBubble checks again later."

    def deactivate(self):
        """Frees one of the key's activations, so the key can move to another computer."""
        key, instance = self.record.get("key"), self.record.get("instance")
        if not (key and instance):
            return True, ""
        answer = deactivate(self.post, key, instance, self.base)
        self._apply(answer)
        if answer == DEACTIVATED:
            return True, "Deactivated. You can use this key on another computer now."
        return False, "Couldn't reach the license server, so the key is still active here. Try again in a moment."

    def start(self):
        """Checks the key now, then once a day, on a background thread."""
        if self._thread:
            return

        def run():
            self.validate(force=True)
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


def install():
    """At launch, before anything writes: settles the tier and puts the device limit on every way of linking."""
    from . import direct, pairing
    p = shared().bootstrap()
    direct.may_link = lambda device: may_link("direct:" + device.lower())
    pairing.may_link = lambda key: may_link(key_id(key))
    return p
