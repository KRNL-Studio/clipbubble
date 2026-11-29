"""ClipBubble Pro: tiers, early supporters, Dodo license keys and the free limits (pro.py)."""
import json
import os
import socket
import stat
import tempfile
import threading
import time
import unittest
from pathlib import Path

from clipbubble import direct, pairing, pro, store
from clipbubble.store import DB, sha

KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPqR3mUOcskK0AMMwJekuAgZW350J/juYdkvePQaexfg"


class FakePrefs:
    def __init__(self, values=None):
        self.values = dict(values or {})

    def get(self, key, default=None):
        return self.values.get(key, default)

    def set(self, key, value):
        self.values[key] = value


class FakeDodo:
    """Answers like Dodo's license endpoints, or raises like a network that isn't there."""

    def __init__(self):
        self.answers = {}
        self.calls = []

    def __call__(self, url, body):
        path = url.rsplit("/", 1)[-1]
        self.calls.append((url, body))
        answer = self.answers.get(path, OSError("offline"))
        if isinstance(answer, Exception):
            raise answer
        status, payload = answer
        return status, payload if isinstance(payload, bytes) else json.dumps(payload).encode()


class Tiers(unittest.TestCase):
    def test_resolve(self):
        self.assertFalse(pro.resolve(None, False, False))
        self.assertTrue(pro.resolve(None, True, False))
        self.assertTrue(pro.resolve(None, False, True))
        self.assertFalse(pro.resolve(False, True, True), "forcing free wins over a key")
        self.assertTrue(pro.resolve(True, False, False))

    def test_override(self):
        for v in ("1", "YES", "true", "pro"):
            self.assertTrue(pro.override({"CLIPBUBBLE_PRO": v}))
        for v in ("0", "no", "False", "free"):
            self.assertFalse(pro.override({"CLIPBUBBLE_PRO": v}))
        self.assertIsNone(pro.override({}))
        self.assertIsNone(pro.override({"CLIPBUBBLE_PRO": "maybe"}))

    def test_since_hours(self):
        saved = pro._shared
        try:
            pro._shared = None
            self.assertEqual(pro.since_hours(), 24)
            pro._shared = pro.Pro(path=Path(tempfile.mkdtemp()) / "pro.json", forced=True).bootstrap(
                FakePrefs(), lambda: False)
            self.assertIsNone(pro.since_hours())
        finally:
            pro._shared = saved


class DeviceLimit(unittest.TestCase):
    def test_can_link(self):
        self.assertTrue(pro.can_link("direct:a", set(), False))
        self.assertFalse(pro.can_link("direct:b", {"direct:a"}, False))
        self.assertTrue(pro.can_link("direct:a", {"direct:a"}, False), "linking the same device again is fine")
        self.assertTrue(pro.can_link("direct:b", {"direct:a", "ssh:c"}, True))

    def test_every_way_of_linking_counts_once(self):
        got = pro.linked_devices(["ABC"], ["studio"], ["studio", "direct:abc", "laptop"], [KEY])
        self.assertEqual(got, {"direct:abc", "ssh:studio", "ssh:laptop", pro.key_id(KEY)})
        self.assertEqual(pro.key_id("restrict " + KEY), pro.key_id(KEY))

    def test_limit_message(self):
        self.assertIn("ROG is on free ClipBubble, which links one device", pro.limit_message("ROG"))
        self.assertEqual(pro.limit_message("ROG"), direct.limit_error("ROG"))


class Pairing(unittest.TestCase):
    def setUp(self):
        self.ssh = Path(tempfile.mkdtemp()) / ".ssh"
        self.saved, pairing.SSH_DIR = pairing.SSH_DIR, self.ssh
        self.addCleanup(setattr, pairing, "SSH_DIR", self.saved)
        self.addCleanup(setattr, pairing, "may_link", None)
        self.paired, self.limited = [], threading.Event()
        self.server = pairing.Server("ROG", self.paired.append, on_limit=self.limited.set)
        self.addCleanup(self.server.stop)

    def ask(self, req):
        with socket.create_connection(("127.0.0.1", self.server.port), timeout=5) as c:
            c.sendall(json.dumps(req).encode() + b"\n")
            return json.loads(c.makefile().readline())

    def test_free_turns_away_a_second_phone(self):
        asked = []
        pairing.may_link = lambda key: asked.append(key) or False
        reply = self.ask({"code": self.server.code, "key": KEY, "name": "iPhone"})
        self.assertFalse(reply["ok"])
        self.assertIn("which links one device", reply["error"])
        self.assertEqual(asked, [KEY])
        self.assertTrue(self.limited.wait(5))
        self.assertFalse((self.ssh / "authorized_keys").exists())
        self.assertEqual(self.paired, [])

    def test_a_wrong_code_never_asks(self):
        pairing.may_link = lambda key: self.fail("asked before the code was right")
        reply = self.ask({"code": "0" * 32, "key": KEY, "name": "iPhone"})
        self.assertIn("code isn't right", reply["error"])
        self.assertFalse(self.limited.is_set())

    def test_allowed_links(self):
        pairing.may_link = lambda key: True
        self.assertTrue(self.ask({"code": self.server.code, "key": KEY, "name": "iPhone"})["ok"])
        self.assertIn(KEY, (self.ssh / "authorized_keys").read_text())


class Direct(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home = Path(temp.name)
        self.a, self.b = direct.DirectIdentity(home / "a"), direct.DirectIdentity(home / "b")
        self.a_peers, self.b_peers = direct.DirectPeers(home / "a"), direct.DirectPeers(home / "b")
        self.client = direct.DirectPairingClient(self.a, self.a_peers, "Client")
        self.server = direct.DirectServer(self.b, self.b_peers, "Server", host="127.0.0.1", port=0)
        self.addCleanup(self.server.close)
        self.addCleanup(setattr, direct, "may_link", None)
        self.addCleanup(setattr, direct, "on_limit", None)
        self.limited = []
        direct.on_limit = self.limited.append

    def test_server_at_the_limit_refuses_a_new_device_and_keeps_an_old_one(self):
        url, _ = self.server.invite(("127.0.0.1",))
        # Both ends share this module here: the client may link the server, the server may not link the client.
        direct.may_link = lambda device: device != self.a.device
        with self.assertRaisesRegex(direct.DirectError, "Server is on free ClipBubble"):
            self.client.pair_qr(url)
        self.assertEqual(self.b_peers.all(), [])
        self.assertEqual(self.limited, ["Client"])

        direct.may_link = None
        url, _ = self.server.invite(("127.0.0.1",))
        self.client.pair_qr(url)
        self.assertEqual(len(self.b_peers.all()), 1)
        direct.may_link = lambda device: False
        url, _ = self.server.invite(("127.0.0.1",))
        self.client.pair_qr(url)
        self.assertEqual(len(self.b_peers.all()), 1, "a device that's linked can pair again at the limit")

    def test_client_at_the_limit_stops_before_connecting(self):
        url, invite = self.server.invite(("127.0.0.1",))
        direct.may_link = lambda device: False
        with self.assertRaisesRegex(direct.DirectError, "Free ClipBubble links one device"):
            self.client.pair_qr(url)
        self.assertEqual(invite.wrong, 0)
        self.assertEqual(self.a_peers.all(), [])
        self.assertEqual(self.b_peers.all(), [])


class EarlySupporters(unittest.TestCase):
    def test_decide(self):
        ask = lambda: True
        self.assertEqual(pro.decide(None, None, ask), pro.EARLY)
        self.assertEqual(pro.decide(None, None, lambda: False), pro.FRESH)
        self.assertEqual(pro.decide(pro.FRESH, None, ask), pro.FRESH, "a saved decision isn't asked again")
        self.assertEqual(pro.decide(None, pro.FRESH, ask), pro.FRESH, "clearing pro.json doesn't make an early supporter")
        self.assertEqual(pro.decide(pro.EARLY, pro.FRESH, ask), pro.FRESH, "new wins when they disagree")
        self.assertEqual(pro.decide(pro.EARLY, None, lambda: False), pro.EARLY)
        self.assertEqual(pro.decide(None, pro.EARLY, lambda: False), pro.EARLY)

    def test_existing_install(self):
        self.assertFalse(pro.existing_install(0, []))
        self.assertFalse(pro.existing_install(0, [pro.MARKER, "pro.whatever"]))
        self.assertTrue(pro.existing_install(3, []))
        self.assertTrue(pro.existing_install(0, ["corner"]))
        self.assertTrue(pro.existing_install(0, ["sync.hosts"]))
        self.assertTrue(pro.existing_install(0, ["save.text"]))

    def test_stored_clips_reads_without_making_a_store(self):
        folder = Path(tempfile.mkdtemp())
        self.assertEqual(pro.stored_clips(folder / "clips.sqlite"), 0)
        self.assertFalse((folder / "clips.sqlite").exists())
        db = DB()
        db.c.execute("DELETE FROM clips")
        db.upsert("text", "kept", None, "T", "t:" + sha("kept"))
        self.assertEqual(pro.stored_clips(store.DB_PATH), 1)

    def test_bootstrap_keeps_the_decision_in_both_places(self):
        path = Path(tempfile.mkdtemp()) / "pro.json"
        prefs = FakePrefs()
        p = pro.Pro(path=path, forced=None).bootstrap(prefs, lambda: True)
        self.assertTrue(p.is_pro)
        self.assertEqual(p.status_text(), "Pro (early supporter)")
        self.assertEqual(prefs.get(pro.MARKER), pro.EARLY)
        self.assertEqual(json.loads(path.read_text())["install"], pro.EARLY)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertTrue(pro.Pro(path=path, forced=None).bootstrap(prefs, lambda: False).is_pro, "kept next launch")

    def test_a_fresh_install_starts_free_and_stays_free(self):
        path = Path(tempfile.mkdtemp()) / "pro.json"
        prefs = FakePrefs()
        p = pro.Pro(path=path, forced=None).bootstrap(prefs, lambda: False)
        self.assertFalse(p.is_pro)
        self.assertEqual(p.status_text(), "Free")
        # Clips and settings show up later; that's not an earlier version.
        self.assertFalse(pro.Pro(path=path, forced=None).bootstrap(prefs, lambda: True).is_pro)
        path.unlink()
        self.assertFalse(pro.Pro(path=path, forced=None).bootstrap(prefs, lambda: True).is_pro, "the marker remembers")

    def test_forcing(self):
        path = Path(tempfile.mkdtemp()) / "pro.json"
        self.assertFalse(pro.Pro(path=path, forced=False).bootstrap(FakePrefs(), lambda: True).is_pro)
        p = pro.Pro(path=path, forced=True).bootstrap(FakePrefs(), lambda: False)
        self.assertEqual(p.status(), "pro")


class Licenses(unittest.TestCase):
    def setUp(self):
        self.path = Path(tempfile.mkdtemp()) / "pro.json"
        self.dodo = FakeDodo()
        self.clock = [1_000_000.0]
        self.changes = []
        self.p = pro.Pro(path=self.path, post=self.dodo, base="https://test.dodopayments.com/", now=lambda: self.clock[0],
                         name=lambda: "ROG", forced=None).bootstrap(FakePrefs(), lambda: False)
        self.p.on_change.append(lambda: self.changes.append(self.p.is_pro))

    def activated(self):
        self.dodo.answers["activate"] = (201, {"id": "lki_123"})
        return self.p.activate("  'KEY-1'\n")

    def test_api_answers(self):
        post = FakeDodo()
        post.answers["activate"] = (201, {"id": "lki_9"})
        self.assertEqual(pro.activate(post, "K", "ROG"), (pro.ACTIVATED, "lki_9"))
        self.assertEqual(post.calls[0], ("https://live.dodopayments.com/licenses/activate",
                                         {"license_key": "K", "name": "ROG"}))
        for status, words in ((403, "isn't active"), (404, "wasn't found"), (422, "already on 3 computers")):
            post.answers["activate"] = (status, {})
            answer, why = pro.activate(post, "K", "ROG")
            self.assertEqual(answer, pro.REFUSED)
            self.assertIn(words, why)
        for broken in ((201, {}), (201, b"<html>"), (500, {}), OSError("down")):
            post.answers["activate"] = broken
            self.assertEqual(pro.activate(post, "K", "ROG"), (pro.OFFLINE, None))

        post.answers["validate"] = (200, {"valid": True})
        self.assertEqual(pro.validate(post, "K", "lki_9"), pro.VALID)
        self.assertEqual(post.calls[-1][1], {"license_key": "K", "license_key_instance_id": "lki_9"})
        post.answers["validate"] = (200, {"valid": False})
        self.assertEqual(pro.validate(post, "K", "lki_9"), pro.INVALID)
        for status in (403, 404):
            post.answers["validate"] = (status, {})
            self.assertEqual(pro.validate(post, "K", "lki_9"), pro.INVALID)
        for unclear in ((422, {}), (502, {}), (200, b"junk"), (200, {"valid": "yes"}), TimeoutError()):
            post.answers["validate"] = unclear
            self.assertEqual(pro.validate(post, "K", "lki_9"), pro.OFFLINE)

        for gone in (200, 403, 404):
            post.answers["deactivate"] = (gone, b"")
            self.assertEqual(pro.deactivate(post, "K", "lki_9"), pro.DEACTIVATED)
        post.answers["deactivate"] = (500, b"")
        self.assertEqual(pro.deactivate(post, "K", "lki_9"), pro.OFFLINE)

    def test_activate_saves_the_key_and_names_the_computer(self):
        ok, msg = self.activated()
        self.assertTrue(ok, msg)
        self.assertEqual(self.dodo.calls[0], ("https://test.dodopayments.com/licenses/activate",
                                              {"license_key": "KEY-1", "name": "ROG"}))
        self.assertTrue(self.p.is_pro)
        self.assertEqual(self.p.status_text(), "Pro")
        self.assertEqual(self.changes, [True])
        saved = json.loads(self.path.read_text())
        self.assertEqual((saved["key"], saved["instance"], saved["valid"]), ("KEY-1", "lki_123", True))
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        again = pro.Pro(path=self.path, post=self.dodo, forced=None).bootstrap(FakePrefs({pro.MARKER: pro.FRESH}),
                                                                                lambda: False)
        self.assertTrue(again.is_pro, "the key is remembered")

    def test_refused_and_offline_activation_leave_free(self):
        self.assertEqual(self.p.activate("   "), (False, "Paste the license key from your receipt email."))
        self.assertEqual(self.dodo.calls, [])
        self.dodo.answers["activate"] = (422, {})
        ok, msg = self.p.activate("KEY")
        self.assertFalse(ok)
        self.assertIn("already on 3 computers", msg)
        self.dodo.answers.pop("activate")
        ok, msg = self.p.activate("KEY")
        self.assertIn("Couldn't reach", msg)
        self.assertFalse(self.p.is_pro)
        self.assertEqual(self.changes, [])

    def test_offline_never_takes_pro_away(self):
        self.activated()
        self.clock[0] += 2 * 86400
        self.assertEqual(self.p.validate(), pro.OFFLINE)
        self.assertTrue(self.p.is_pro)
        self.assertIn("Pro stays on", self.p.recheck())
        self.dodo.answers["validate"] = (503, {})
        self.assertEqual(self.p.validate(force=True), pro.OFFLINE)
        self.assertTrue(self.p.is_pro)

    def test_revoked_key_drops_to_free(self):
        self.activated()
        self.dodo.answers["validate"] = (200, {"valid": False})
        self.assertIn("no longer active", self.p.recheck())
        self.assertFalse(self.p.is_pro)
        self.assertEqual(self.changes, [True, False])
        self.dodo.answers["validate"] = (200, {"valid": True})
        self.assertIn("is active", self.p.recheck())
        self.assertTrue(self.p.is_pro)

    def test_checks_once_a_day_and_waits_an_hour_after_no_answer(self):
        self.activated()
        self.dodo.answers["validate"] = (200, {"valid": True})
        self.assertIsNone(self.p.validate(), "just activated")
        self.clock[0] += 86400
        self.assertEqual(self.p.validate(), pro.VALID)
        self.clock[0] += 3600
        self.assertIsNone(self.p.validate())
        self.clock[0] += 86400
        self.dodo.answers.pop("validate")
        self.assertEqual(self.p.validate(), pro.OFFLINE)
        self.clock[0] += 60
        self.assertIsNone(self.p.validate(), "an unanswered try waits")
        self.clock[0] += 3600
        self.dodo.answers["validate"] = (200, {"valid": True})
        self.assertEqual(self.p.validate(), pro.VALID)

    def test_deactivate(self):
        self.activated()
        ok, msg = self.p.deactivate()
        self.assertFalse(ok, "offline keeps the key here")
        self.assertTrue(self.p.is_pro)
        self.dodo.answers["deactivate"] = (200, b"")
        ok, msg = self.p.deactivate()
        self.assertTrue(ok)
        self.assertIn("another computer", msg)
        self.assertEqual(self.dodo.calls[-1][1], {"license_key": "KEY-1", "license_key_instance_id": "lki_123"})
        self.assertFalse(self.p.is_pro)
        self.assertNotIn("key", json.loads(self.path.read_text()))
        self.assertEqual(self.p.record["install"], pro.FRESH, "the early-supporter decision stays")
        self.assertIn("Enter your license key", self.p.recheck())

    def test_early_supporter_with_a_key_shows_pro(self):
        p = pro.Pro(path=Path(tempfile.mkdtemp()) / "pro.json", post=self.dodo, name=lambda: "ROG",
                    forced=None).bootstrap(FakePrefs(), lambda: True)
        self.assertEqual(p.status_text(), "Pro (early supporter)")
        self.dodo.answers["activate"] = (201, {"id": "lki_1"})
        p.activate("K")
        self.assertEqual(p.status_text(), "Pro")
        self.dodo.answers["validate"] = (200, {"valid": False})
        p.recheck()
        self.assertTrue(p.is_pro, "a revoked key doesn't take an early supporter's Pro")


class HiddenHistory(unittest.TestCase):
    def setUp(self):
        self.db = DB()
        self.db.c.execute("DELETE FROM clips")
        now = time.time()
        for i, hours in enumerate((1, 5, 30, 50, 100)):
            self.db.insert_if_missing("text", f"clip {i}", "Notes", "t:" + sha(f"clip {i}"), now - hours * 3600)
        self.db.insert_if_missing("text", "too old", "Notes", "t:" + sha("too old"), now - 8 * 86400)

    def test_free_shows_a_day_and_counts_the_rest(self):
        self.assertEqual(len(self.db.clips(since_hours=24)), 2)
        self.assertEqual(self.db.count_older(24), 3, "past the 7 days kept isn't counted")
        self.assertEqual(len(self.db.clips()), 5, "nothing is deleted")
        self.assertEqual(self.db.count_older(24, query="clip 3"), 1)
        self.assertEqual(self.db.count_older(24, kind="image"), 0)


if __name__ == "__main__":
    unittest.main()
