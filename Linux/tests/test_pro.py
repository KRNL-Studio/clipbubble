"""ClipBubble Pro: tiers, Dodo license keys and the free limits (pro.py)."""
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
    def test_since_hours(self):
        saved = pro._shared
        try:
            pro._shared = None
            self.assertEqual(pro.since_hours(), 24)
            pro._shared = pro.Pro(path=Path(tempfile.mkdtemp()) / "pro.json", forced=True).bootstrap()
            self.assertIsNone(pro.since_hours())
        finally:
            pro._shared = saved


class DeviceLimit(unittest.TestCase):
    def test_can_link(self):
        self.assertTrue(pro.can_link("direct:a", set(), False))
        self.assertFalse(pro.can_link("direct:b", {"direct:a"}, False))
        self.assertTrue(pro.can_link("direct:a", {"direct:a"}, False), "linking the same device again is fine")
        self.assertTrue(pro.can_link("direct:b", {"direct:a", "ssh:c"}, True))

    def test_plan_change_preserves_first_connection_and_all_pairings(self):
        from types import SimpleNamespace
        from unittest.mock import Mock
        from clipbubble.engine import Engine
        engine = Engine.__new__(Engine)
        engine.single_peer = False
        a, b = [SimpleNamespace(peer=SimpleNamespace(device=id_), close=Mock()) for id_ in ("A", "B")]
        engine.sessions, engine.links = [a, b], {"first": Mock(), "second": Mock()}
        engine.set_single_peer(True)
        a.close.assert_not_called()
        b.close.assert_called_once()
        engine.sessions.remove(b)
        self.assertTrue(engine.accepts_peer("a"))
        self.assertFalse(engine.accepts_peer("b"))
        engine.set_single_peer(False)
        self.assertTrue(engine.accepts_peer("b"))
        engine.links["second"].redial.assert_called_once()

    def test_every_way_of_linking_counts_once(self):
        got = pro.linked_devices(["ABC"], ["studio"], ["studio", "direct:abc", "laptop"], [KEY])
        self.assertEqual(got, {"direct:abc", "ssh:studio", "ssh:laptop", pro.key_id(KEY)})
        self.assertEqual(pro.key_id("restrict " + KEY), pro.key_id(KEY))

    def test_limit_message(self):
        self.assertIn("ROG already has a linked device", pro.limit_message("ROG"))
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
        self.assertIn("already has a linked device", reply["error"])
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
        with self.assertRaisesRegex(direct.DirectError, "Server already has a linked device"):
            self.client.pair_qr(url)
        self.assertEqual(self.b_peers.all(), [])
        deadline = time.monotonic() + 5  # The server says so on its own thread, right after it answers.
        while not self.limited and time.monotonic() < deadline:
            time.sleep(0.01)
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


class Licenses(unittest.TestCase):
    def setUp(self):
        self.path = Path(tempfile.mkdtemp()) / "pro.json"
        self.dodo = FakeDodo()
        self.clock = [1_000_000.0]
        self.changes = []
        self.p = pro.Pro(path=self.path, post=self.dodo, base="https://test.dodopayments.com/", now=lambda: self.clock[0],
                         name=lambda: "ROG", forced=None).bootstrap()
        self.p.on_change.append(lambda: self.changes.append(self.p.is_pro))

    def activated(self):
        self.dodo.answers["activate"] = (201, {"product": {"product_id": "pdt_0NuZLQFARjCtfJBiEoBBY"}, "id": "lki_123"})
        return self.p.activate("  'KEY-1'\n")

    def test_headless_license_and_running_service(self):
        import io
        from contextlib import redirect_stdout
        from unittest.mock import patch
        service = pro.Pro(path=self.path).bootstrap()
        self.dodo.answers["activate"] = (201, {"product": {"product_id": pro.PRODUCT_ID}, "id": "lki_headless"})
        self.dodo.answers["validate"] = (200, {"valid": True})
        self.dodo.answers["deactivate"] = (200, b"")
        output = io.StringIO()
        with patch.object(pro, "_shared", self.p), patch("getpass.getpass", return_value="KEY-CLI"), redirect_stdout(output):
            with self.assertRaises(ValueError):
                pro.command(["activate", "KEY-CLI"])
            self.assertEqual(pro.command(["activate"]), 0)
            self.assertEqual(pro.command(["check"]), 0)
            self.assertEqual(pro.command(["status"]), 0)
            service.reload()
            self.assertTrue(service.is_pro)
            self.assertEqual(pro.command(["deactivate"]), 0)
            service.reload()
            self.assertFalse(service.is_pro)
        self.assertNotIn("KEY-CLI", output.getvalue())

    def test_api_answers(self):
        post = FakeDodo()
        post.answers["activate"] = (201, {"product": {"product_id": "pdt_0NuZLQFARjCtfJBiEoBBY"}, "id": "lki_9"})
        self.assertEqual(pro.activate(post, "K", "ROG"), (pro.ACTIVATED, "lki_9"))
        self.assertEqual(post.calls[0], ("https://live.dodopayments.com/licenses/activate",
                                         {"license_key": "K", "name": "ROG"}))
        for wrong in (None, {}, {"product_id": "different"}):
            post.answers["activate"] = (201, {"id": "lki_other", "product": wrong})
            self.assertEqual(pro.activate(post, "K", "ROG")[0], pro.REFUSED)
            self.assertEqual(post.calls[-1][1]["license_key_instance_id"], "lki_other")
        for status, words in ((403, "isn't active"), (404, "wasn't found"), (422, "couldn't be activated")):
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
        again = pro.Pro(path=self.path, post=self.dodo, forced=None).bootstrap()
        self.assertTrue(again.is_pro, "the key is remembered")

    def test_refused_and_offline_activation_leave_free(self):
        self.assertEqual(self.p.activate("   "), (False, "Paste the license key from your receipt email."))
        self.assertEqual(self.dodo.calls, [])
        self.dodo.answers["activate"] = (422, {})
        ok, msg = self.p.activate("KEY")
        self.assertFalse(ok)
        self.assertIn("couldn't be activated", msg)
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
        self.assertIn("access is unchanged", self.p.recheck())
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
        self.assertIn("other devices", msg)
        self.assertEqual(self.dodo.calls[-1][1], {"license_key": "KEY-1", "license_key_instance_id": "lki_123"})
        self.assertFalse(self.p.is_pro)
        self.assertNotIn("key", json.loads(self.path.read_text()))
        self.assertIn("Enter your license key", self.p.recheck())

    def test_unlicensed_install_remains_free(self):
        self.path.write_text(json.dumps({"install": "early"}))
        from unittest.mock import patch
        with patch.dict(os.environ, {"CLIPBUBBLE_PRO": "1"}):
            self.assertFalse(pro.Pro(path=self.path).bootstrap().is_pro)

    def test_cannot_persist_activation(self):
        from unittest.mock import patch
        with patch.object(pro, "_write", return_value=False):
            ok, message = self.activated()
        self.assertFalse(ok)
        self.assertIn("save", message)
        self.assertFalse(self.p.is_pro)
        self.assertTrue(self.dodo.calls[-1][0].endswith("/deactivate"))

    def test_late_validation_does_not_reactivate_after_deactivation(self):
        self.activated()
        self.dodo.answers["deactivate"] = (200, b"")
        def post(url, body):
            if url.endswith("/validate"):
                self.assertTrue(self.p.deactivate()[0])
                return 200, b'{"valid": true}'
            return self.dodo(url, body)
        self.p.post = post
        self.assertIsNone(self.p.validate(force=True))
        self.assertNotIn("key", self.p.record)
        self.assertFalse(self.p.is_pro)


class HiddenHistory(unittest.TestCase):
    def setUp(self):
        self.db = DB()
        self.db.c.execute("DELETE FROM clips")
        now = time.time()
        for i, hours in enumerate((1, 5, 30, 50, 100)):
            self.db.insert_if_missing("text", f"clip {i}", "Notes", "t:" + sha(f"clip {i}"), now - hours * 3600)
        self.db.insert_if_missing("text", "too old", "Notes", "t:" + sha("too old"), now - 8 * 86400)

    def test_agent_cannot_extend_history_with_a_known_id(self):
        from clipbubble.mcp import Server
        from unittest.mock import patch
        server = Server()
        server.db = self.db
        old = self.db.clips(query="clip 3")[0]
        with patch.object(pro, "since_hours", return_value=24):
            for hours in (0, 168, None, 9999):
                response = server.call("clipboard_history", {"query": "clip 3", "since_hours": hours})
                self.assertEqual(response["content"][0]["text"], "No clipboard items match.")
            self.assertTrue(server.call("clipboard_get", {"id": old.id})["isError"])
        with patch.object(pro, "since_hours", return_value=None):
            self.assertIn("clip 3", server.call("clipboard_get", {"id": old.id})["content"][0]["text"])
            response = server.call("clipboard_history", {"query": "too old", "since_hours": 9999})
            self.assertEqual(response["content"][0]["text"], "No clipboard items match.")

    def test_free_shows_a_day_and_counts_the_rest(self):
        self.assertEqual(len(self.db.clips(since_hours=24)), 2)
        self.assertEqual(self.db.count_older(24), 3, "past the 7 days kept isn't counted")
        self.assertEqual(len(self.db.clips()), 5, "nothing is deleted")
        self.assertEqual(self.db.count_older(24, query="clip 3"), 1)
        self.assertEqual(self.db.count_older(24, kind="image"), 0)


if __name__ == "__main__":
    unittest.main()
