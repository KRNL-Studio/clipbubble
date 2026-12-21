using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Sockets;
using System.Text;
using System.Threading;
#if NETFRAMEWORK
using System.Windows;

namespace ClipBubble.Tests;
#else
namespace ClipBubble.SyncTests;
#endif

/// ClipBubble Pro: tiers, Dodo license keys and the free limits (Sources/Pro.cs).
static partial class Program
{
    const string PhoneKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPqR3mUOcskK0AMMwJekuAgZW350J/juYdkvePQaexfg";

    /// Answers like Dodo's license endpoints. A path with no answer is a network that isn't there.
    sealed class FakeDodo
    {
        public readonly Dictionary<string, (int Status, string Body)> Answers = new();
        public readonly List<(string Url, Dictionary<string, object?> Body)> Calls = new();

        public (int Status, string Body)? Post(string url, string json)
        {
            Calls.Add((url, new System.Web.Script.Serialization.JavaScriptSerializer().Deserialize<Dictionary<string, object?>>(json)));
            return Answers.TryGetValue(url.Substring(url.LastIndexOf('/') + 1), out var a) ? a : null;
        }
    }

    sealed class UnwritableVault : IProVault
    {
        public ProRecord? Load() => null;
        public bool Save(ProRecord record) => false;
    }

    static ProStore NewStore(FakeDodo dodo, Func<double> now, IProVault? vault = null) =>
        new ProStore(vault ?? new MemoryVault(), dodo.Post, "https://test.dodopayments.com/",
            now, () => "Test PC").Bootstrap();

    static IEnumerable<(string, Action)> ProTests() => new (string, Action)[]
    {
        ("Pro: tiers resolve, and forcing Pro needs a Debug build", () =>
        {
            Check(Tier.Override(new[] { "ClipBubble.exe", "--pro", "yes" }, null, true) == true, "--pro yes in a Debug build");
            Check(Tier.Override(new[] { "ClipBubble.exe", "--pro", "yes" }, null, false) == null, "but not in a release");
            Check(Tier.Override(new[] { "ClipBubble.exe", "-pro", "NO" }, null, false) == false, "forcing free works anywhere");
            Check(Tier.Override(new[] { "ClipBubble.exe" }, "0", false) == false, "CLIPBUBBLE_PRO=0");
            Check(Tier.Override(new[] { "ClipBubble.exe" }, "1", true) == true, "CLIPBUBBLE_PRO=1 in a Debug build");
            Check(Tier.Override(new[] { "ClipBubble.exe", "--pro", "no" }, "1", true) == false, "the argument wins over the environment");
            Check(Tier.Override(new[] { "ClipBubble.exe" }, "maybe", true) == null, "anything else is no override");
            Tier.Set(false);
            Check(Tier.SinceHours == 24, "free shows a day");
            Tier.Set(true);
            Check(Tier.SinceHours == null, "Pro shows everything kept");
        }),

#if !NETFRAMEWORK
        ("Pro: a plan change keeps the first peer and restores saved pairings on upgrade", () =>
        {
            var engine = new Engine("Windows test");
            using var done = new ManualResetEventSlim();
            var first = new Session(Stream.Null, Stream.Null, engine) { Peer = new Hello(1, "one", "One", "ios", "test", Engine.Now) };
            var second = new Session(Stream.Null, Stream.Null, engine) { Peer = new Hello(1, "two", "Two", "ios", "test", Engine.Now) };
            engine.Post(() => { engine.Sessions.Add(first); engine.Sessions.Add(second); });
            engine.SetSinglePeer(true);
            engine.Post(done.Set);
            Check(done.Wait(5000) && engine.Sessions.SequenceEqual(new[] { first }), "keeps the first session");
            done.Reset();
            var denied = new Session(Stream.Null, Stream.Null, engine);
            var restored = new Session(Stream.Null, Stream.Null, engine);
            engine.Post(() => engine.Handle(second.Peer!, denied));
            engine.SetSinglePeer(false);
            engine.Post(() => { engine.Handle(second.Peer!, restored); done.Set(); });
            Check(done.Wait(5000) && denied.Peer == null && restored.Peer?.Device == "two", "second device allowed only after upgrade");
            engine.Post(() => { first.Close(); restored.Close(); });
        }),
#endif
        ("Pro: free links one device, however it was linked, and the same one again", () =>
        {
            Check(Tier.CanLink("direct:a", new HashSet<string>(), false), "the first one");
            Check(!Tier.CanLink("direct:b", new HashSet<string> { "direct:a" }, false), "not a second");
            Check(Tier.CanLink("direct:a", new HashSet<string> { "direct:a" }, false), "linking the same one again");
            Check(Tier.CanLink("ssh:c", new HashSet<string> { "direct:a", "ssh:b" }, true), "any number on Pro");
            var all = LinkedDevices.Collect(new[] { "ABC" }, new[] { "studio", "direct:abc", "laptop" }, new[] { PhoneKey, "AAAAbody" });
            Check(all.SetEquals(new[] { "direct:abc", "ssh:studio", "ssh:laptop", LinkedDevices.Key(PhoneKey), "key:AAAAbody" }), string.Join(",", all));
            Check(LinkedDevices.Key(PhoneKey) == LinkedDevices.Key("restrict " + PhoneKey.Split(' ')[1]), "a key is its body");

            LinkedPhones.Add("AAAAone", "Rohit's iPhone");
            LinkedPhones.Add("AAAAone", "Rohit's iPhone");
            Check(LinkedPhones.All().SequenceEqual(new[] { ("Rohit's iPhone", "AAAAone") }), "remembered once");
            Prefs.Reload();
            Check(LinkedPhones.All().Length == 1, "and after a restart");
            Tier.Set(false);
            Check(Tier.MayLink("key:AAAAone") && !Tier.MayLink("ssh:studio") && !Tier.MayLinkAnother, "a phone that linked here counts");
            LinkedPhones.Remove("AAAAone");
            Prefs.Set("sync.hosts", new[] { "studio" });
            Check(Tier.MayLink("ssh:studio") && !Tier.MayLink("key:AAAAone"), "so does a host that's switched on");
            Prefs.Set("sync.hosts", new[] { DirectPeers.Prefix + "abc" });
            Check(Tier.MayLinkAnother, "a Direct host only counts through its Direct device");
            Tier.Set(true);
            Check(Tier.MayLink("ssh:anything"), "Pro links them all");
            Prefs.Set("sync.hosts", null);
        }),

        ("Pro: unlinking takes only that key out of authorized_keys", () =>
        {
            var file = Path.Combine(Paths.Dir, "authorized_keys_test");
            File.WriteAllBytes(file, Encoding.UTF8.GetBytes("ssh-ed25519 AAAAother laptop\r\n"));
            AuthorizedKeys.Add(file, "restrict " + PhoneKey + " ClipBubble on iPhone", PhoneKey.Split(' ')[1]);
            Check(AuthorizedKeys.Remove(file, PhoneKey.Split(' ')[1]), "it was there");
            Check(File.ReadAllText(file) == "ssh-ed25519 AAAAother laptop\r\n", "the other key stays byte for byte: " + File.ReadAllText(file));
            Check(!AuthorizedKeys.Remove(file, PhoneKey.Split(' ')[1]), "nothing to take out the second time");
        }),

        ("Pro: old settings and local clips are not licenses", () =>
        {
            using (var db = new Db()) db.Upsert(ClipKind.Text, "kept", null, "Notepad", "t:kept");
            var legacy = new MemoryVault { Saved = ProRecord.Parse(@"{""install"":""early"",""valid"":false}") };
            var existing = new ProStore(legacy).Bootstrap();
            Check(!existing.IsPro && existing.StatusText == "Free" && !Tier.IsPro, "unlicensed upgrade");
            Check(new ProStore(new MemoryVault(), forced: true).Bootstrap().IsPro, "test tier");
            Check(!new ProStore(new MemoryVault(), forced: false).Bootstrap().IsPro, "forced free");
        }),

        ("Pro: Dodo's answers, read carefully", () =>
        {
            var dodo = new FakeDodo();
            dodo.Answers["activate"] = (201, @"{""product"": {""product_id"": ""pdt_0NuZLQFARjCtfJBiEoBBY""}, ""id"": ""lki_9""}");
            var r = LicenseApi.Activate(dodo.Post, "K", "Test PC");
            Check(r.Kind == LicenseAnswer.Activated && r.Detail == "lki_9", r.ToString());
            Check(dodo.Calls[0].Url == "https://live.dodopayments.com/licenses/activate", dodo.Calls[0].Url);
            Check((string?)dodo.Calls[0].Body["license_key"] == "K" && (string?)dodo.Calls[0].Body["name"] == "Test PC", "sends the key and this PC's name");
            dodo.Answers["activate"] = (201, @"{""id"":""lki_other"",""product"":{""product_id"":""different""}}");
            Check(LicenseApi.Activate(dodo.Post, "K", "Test PC").Kind == LicenseAnswer.Refused &&
                  dodo.Calls.Last().Url.EndsWith("/deactivate"), "unrelated product refused and released");
            foreach (var (status, words) in new[] { (403, "isn't active"), (404, "wasn't found"), (422, "couldn't be activated") })
            {
                dodo.Answers["activate"] = (status, "{}");
                r = LicenseApi.Activate(dodo.Post, "K", "Test PC");
                Check(r.Kind == LicenseAnswer.Refused && r.Detail!.Contains(words), $"{status}: {r.Detail}");
            }
            foreach (var broken in new[] { (201, "{}"), (201, "<html>"), (500, "{}") })
            {
                dodo.Answers["activate"] = broken;
                Check(LicenseApi.Activate(dodo.Post, "K", "Test PC").Kind == LicenseAnswer.Offline, "not an answer: " + broken);
            }
            dodo.Answers.Remove("activate");
            Check(LicenseApi.Activate(dodo.Post, "K", "Test PC").Kind == LicenseAnswer.Offline, "no network");

            dodo.Answers["validate"] = (200, @"{""valid"": true}");
            Check(LicenseApi.Validate(dodo.Post, "K", "lki_9").Kind == LicenseAnswer.Valid, "valid");
            Check((string?)dodo.Calls.Last().Body["license_key_instance_id"] == "lki_9", "names the activation");
            dodo.Answers["validate"] = (200, @"{""valid"": false}");
            Check(LicenseApi.Validate(dodo.Post, "K", "lki_9").Kind == LicenseAnswer.Invalid, "not valid");
            foreach (var status in new[] { 403, 404 })
            {
                dodo.Answers["validate"] = (status, "");
                Check(LicenseApi.Validate(dodo.Post, "K", "lki_9").Kind == LicenseAnswer.Invalid, $"{status} is no such key");
            }
            foreach (var unclear in new[] { (422, "{}"), (502, ""), (200, "junk"), (200, @"{""valid"": ""yes""}") })
            {
                dodo.Answers["validate"] = unclear;
                Check(LicenseApi.Validate(dodo.Post, "K", "lki_9").Kind == LicenseAnswer.Offline, "unclear: " + unclear);
            }
            foreach (var gone in new[] { 200, 403, 404 })
            {
                dodo.Answers["deactivate"] = (gone, "");
                Check(LicenseApi.Deactivate(dodo.Post, "K", "lki_9").Kind == LicenseAnswer.Deactivated, $"{gone} means it's gone");
            }
            dodo.Answers["deactivate"] = (500, "");
            Check(LicenseApi.Deactivate(dodo.Post, "K", "lki_9").Kind == LicenseAnswer.Offline, "500 isn't an answer");
            Check(LicenseApi.Clean("  \"KEY-1\"\r\n") == "KEY-1", "pasted keys are cleaned up");
        }),

        ("Pro: a license key turns Pro on, survives being offline, and can move to another PC", () =>
        {
            var dodo = new FakeDodo();
            var clock = 1_000_000.0;
            var vault = new MemoryVault();
            var pro = NewStore(dodo, () => clock, vault);
            var changes = new List<bool>();
            pro.Changed += () => changes.Add(pro.IsPro);
            Check(!pro.IsPro, "starts free");

            Check(pro.Activate("   ") == (false, "Paste the license key from your receipt email.") && dodo.Calls.Count == 0, "an empty key asks nothing");
            dodo.Answers["activate"] = (422, "{}");
            var (ok, message) = pro.Activate("KEY-1");
            Check(!ok && message.Contains("couldn't be activated") && !pro.IsPro, message);
            dodo.Answers.Remove("activate");
            (ok, message) = pro.Activate("KEY-1");
            Check(!ok && message.Contains("Couldn't reach"), message);

            dodo.Answers["activate"] = (201, @"{""product"": {""product_id"": ""pdt_0NuZLQFARjCtfJBiEoBBY""}, ""id"": ""lki_1""}");
            (ok, message) = pro.Activate(" 'KEY-1' ");
            Check(ok && pro.IsPro && Tier.IsPro && pro.StatusText == "Pro", message);
            Check(dodo.Calls.Last().Url == "https://test.dodopayments.com/licenses/activate", dodo.Calls.Last().Url);
            Check(vault.Saved is { Key: "KEY-1", Instance: "lki_1", Valid: true }, "saved");
            Check(changes.SequenceEqual(new[] { true }), "said so once");
            Check(NewStore(dodo, () => clock, vault).IsPro, "remembered at the next launch");

            Check(pro.Validate() == null, "just activated, so not due");
            clock += 2 * 86400;
            Check(pro.Validate() == LicenseAnswer.Offline && pro.IsPro, "offline keeps Pro");
            Check(pro.Validate() == null, "an unanswered try waits an hour");
            dodo.Answers["validate"] = (503, "");
            Check(pro.Recheck().Contains("access is unchanged") && pro.IsPro, "a server error keeps Pro too");
            dodo.Answers["validate"] = (200, @"{""valid"": true}");
            clock += 3600;
            Check(pro.Validate() == LicenseAnswer.Valid, "checked once a day");
            clock += 3600;
            Check(pro.Validate() == null, "and not again so soon");

            dodo.Answers["validate"] = (200, @"{""valid"": false}");
            Check(pro.Recheck().Contains("no longer active") && !pro.IsPro && !Tier.IsPro, "a revoked key goes back to free");
            dodo.Answers["validate"] = (200, @"{""valid"": true}");
            Check(pro.Recheck().Contains("is active") && pro.IsPro, "and back when it's valid again");

            (ok, _) = pro.Deactivate();
            Check(!ok && pro.IsPro, "offline keeps the key here");
            dodo.Answers["deactivate"] = (200, "");
            (ok, message) = pro.Deactivate();
            Check(ok && message.Contains("other devices") && !pro.IsPro, message);
            Check((string?)dodo.Calls.Last().Body["license_key_instance_id"] == "lki_1", "deactivates this PC's activation");
            Check(vault.Saved is { Key: null, Instance: null }, "the key is gone");
            Check(pro.Recheck().Contains("Enter your license key"), "nothing to check");
        }),

        ("Pro: release the activation if local storage fails", () =>
        {
            var dodo = new FakeDodo();
            dodo.Answers["activate"] = (201, @"{""product"":{""product_id"":""pdt_0NuZLQFARjCtfJBiEoBBY""},""id"":""lki_88""}");
            var store = NewStore(dodo, () => 1_000_000, new UnwritableVault());
            var (ok, why) = store.Activate("KEY");
            Check(!ok && !store.IsPro && store.Record.Key == null && why.Contains("save"), why);
            Check(dodo.Calls.Last().Url.EndsWith("/deactivate"), "release the unsaved activation");
        }),

        ("Pro: a late validation cannot restore a removed key", () =>
        {
            var initial = new ProRecord { Key = "KEY", Instance = "lki_1", Valid = true };
            var vault = new MemoryVault { Saved = initial };
            ProStore? store = null;
            store = new ProStore(vault, (url, _) =>
            {
                if (!url.EndsWith("/validate")) return (200, "");
                Check(store!.Deactivate().Ok, "removed");
                return (200, @"{""valid"":true}");
            }).Bootstrap();
            Check(store.Validate(force: true) == null && !store.IsPro && store.Record.Key == null, "ignored stale reply");
        }),

#if NETFRAMEWORK
        ("Pro: the license file is encrypted for this Windows account", () =>
        {
            var path = Path.Combine(Paths.Dir, "pro-test.dat");
            var vault = new DpapiVault(path);
            Check(vault.Load() == null, "nothing yet");
            Check(vault.Save(new ProRecord { Key = "SECRET-KEY", Instance = "lki_3", Valid = true, Checked = 12.5 }), "saved");
            Check(!Encoding.UTF8.GetString(File.ReadAllBytes(path)).Contains("SECRET-KEY"), "not readable as text");
            var back = vault.Load();
            Check(back is { Key: "SECRET-KEY", Instance: "lki_3", Valid: true, Checked: 12.5 }, back?.ToJson() ?? "null");
            File.WriteAllText(path, "garbage");
            Check(vault.Load() == null, "a damaged file reads as nothing");
        }),

        ("Pro: free hides history older than a day behind a row, and deletes nothing", () =>
        {
            using (var db = new Db())
            {
                foreach (var (text, hours) in new[] { ("a", 1), ("b", 5), ("c", 30), ("d", 50), ("e", 100) })
                    db.InsertIfMissing(ClipKind.Text, text, "Notepad", "t:" + text, DateTime.Now.AddHours(-hours));
                db.InsertIfMissing(ClipKind.Text, "too old", "Notepad", "t:old", DateTime.Now.AddDays(-8));
                Check(db.CountOlder(24) == 3, "past the 7 days kept isn't counted: " + db.CountOlder(24));
                Check(db.CountOlder(24, query: "c") == 1 && db.CountOlder(24, kind: ClipKind.Image) == 0, "with the same filters as the list");
                Check(db.CountOlder(24, query: "Notepad") == 3, "source names match the same way as in search");
            }
            Tier.Set(false);
            var model = new Model();
            model.Refresh();
            Check(model.Clips.Select(c => c.Text).SequenceEqual(new[] { "a", "b" }) && model.Locked == 3, $"{model.Clips.Count} shown, {model.Locked} locked");
            Check(model.Recent.Count == 2, "the peek shows the same day");
            var panel = new PanelView(model, () => new SettingsView(model, TestApp.Value));
            var row = Descendants(panel).OfType<LockedRow>().Single();
            Check(row.Visibility == Visibility.Visible, "the row shows");
            Check(Descendants(row).OfType<System.Windows.Controls.TextBlock>().Any(t => t.Text == "3 older items"), "and says how many");
            Check(LockedRow.Title(1) == "1 older item", LockedRow.Title(1));
            Click(row);
            Check(model.Upgrade == "history", "it opens Pro");
            var page = Descendants(panel).OfType<UpgradeView>().Single();
            Check(Descendants(page).OfType<System.Windows.Controls.TextBlock>().Any(t => t.Text == "See your whole week"), "about history");
            model.Upgrade = null;
            Check(!Descendants(panel).OfType<UpgradeView>().Any(), "and closes");
            Tier.Set(true);
            model.Refresh();
            Check(model.Clips.Count == 5 && model.Locked == 0 && row.Visibility == Visibility.Collapsed, "Pro shows the whole week");
        }),

        ("Pro: Settings shows the tier, the price and where the key goes", () =>
        {
            var dodo = new FakeDodo();
            ProStore.Shared = NewStore(dodo, () => 1_000_000);
            var model = new Model();
            var settings = new SettingsView(model, TestApp.Value);
            List<string> Words() => Descendants(settings).OfType<System.Windows.Controls.TextBlock>().Select(t => t.Text).ToList();
            Check(Words().Contains("Free") && Words().Contains("Buy Pro · $5 once"), string.Join(" | ", Words()));
            Check(Descendants(settings).OfType<LicenseKeyEntry>().Count() == 1, "a box for the key");
            Check(Words().Contains("Hide tile until needed") && Words().IndexOf("Hide tile until needed") < Words().IndexOf("Free"), "after the other settings");
            var more = Descendants(settings).OfType<System.Windows.Controls.TextBlock>().Single(t => t.Text == "See what Pro adds");
            Click(more);
            Check(model.Upgrade == "settings", "opens the Pro page");
        }),

#endif
        ("Pro: agent queries cannot extend the plan", () =>
        {
            Tier.Set(false);
            Check(Tier.HistoryHours(0) == 24 && Tier.HistoryHours(9999) == 24 && Tier.HistoryHours(2) == 2, "free");
            Tier.Set(true);
            Check(Tier.HistoryHours(9999) == 168 && Tier.HistoryHours(2) == 2, "pro");
        }),

        ("Pro: the pairing listener turns away a second device on free", () =>
        {
            Pairing.MayLink = _ => false;
            var notes = new List<string>();
            var done = new ManualResetEventSlim();
            var limited = new ManualResetEventSlim();
            var p = new Pairing("Test PC", note => { notes.Add(note); done.Set(); }) { OnLimit = limited.Set };
            try
            {
                var q = new Uri(p.Link).Query.TrimStart('?').Split('&').Select(kv => kv.Split('=')).ToDictionary(kv => kv[0], kv => Uri.UnescapeDataString(kv[1]));
                using var c = new TcpClient("127.0.0.1", int.Parse(q["p"]));
                var stream = c.GetStream();
                var ask = Encoding.UTF8.GetBytes(Store.Json.Serialize(new Dictionary<string, object> { ["code"] = q["c"], ["key"] = PhoneKey, ["name"] = "Second iPhone" }) + "\n");
                stream.Write(ask, 0, ask.Length);
                var reply = new StreamReader(stream).ReadLine() ?? "";
                Check(reply.Contains("Test PC already has a linked device"), reply);
                Check(done.Wait(5000) && notes.Single().Contains("Second iPhone wanted to link"), string.Join(",", notes));
                Check(limited.Wait(5000), "told the app, which opens Pro");
                Check(LinkedPhones.All().Length == 0, "nothing was linked");
            }
            finally
            {
                p.Stop();
                Pairing.MayLink = _ => true;
            }
        }),
    };
}
