using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Windows;

namespace ClipBubble.Tests;

/// ClipBubble Pro: tiers, early supporters, Dodo license keys and the free limits (Sources/Pro.cs).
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

    static ProStore NewStore(FakeDodo dodo, Func<double> now, IProVault? vault = null, bool existing = false) =>
        new ProStore(vault ?? new MemoryVault(), new IInstallMarker[] { new MemoryMarker() }, dodo.Post, "https://test.dodopayments.com/",
            now, () => "Test PC").Bootstrap(() => existing);

    static IEnumerable<(string, Action)> ProTests() => new (string, Action)[]
    {
        ("Pro: tiers resolve, and forcing Pro needs a Debug build", () =>
        {
            Check(!Tier.Resolve(null, false, false), "free by default");
            Check(Tier.Resolve(null, true, false) && Tier.Resolve(null, false, true), "early supporters and keys have Pro");
            Check(!Tier.Resolve(false, true, true), "forcing free wins over a key");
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

        ("Pro: early supporters are decided once and kept", () =>
        {
            Check(Grandfather.Decide(new string?[] { null, null }, () => true) == Grandfather.Early, "an earlier version's data");
            Check(Grandfather.Decide(new string?[] { null, null }, () => false) == Grandfather.Fresh, "a new install");
            Check(Grandfather.Decide(new string?[] { Grandfather.Fresh, null }, () => true) == Grandfather.Fresh, "a saved decision isn't asked again");
            Check(Grandfather.Decide(new string?[] { null, Grandfather.Fresh }, () => true) == Grandfather.Fresh, "deleting the license file doesn't make an early supporter");
            Check(Grandfather.Decide(new string?[] { Grandfather.Early, Grandfather.Fresh }, () => true) == Grandfather.Fresh, "new wins when they disagree");
            Check(Grandfather.Decide(new string?[] { null, Grandfather.Early }, () => false) == Grandfather.Early, "early is kept too");
            Check(!Grandfather.ExistingInstall(0, new[] { Grandfather.MarkerKey, "mascot.active" }), "nothing an earlier version leaves");
            Check(Grandfather.ExistingInstall(2, Array.Empty<string>()), "clips");
            Check(Grandfather.ExistingInstall(0, new[] { "corner" }) && Grandfather.ExistingInstall(0, new[] { "sync.hosts" })
                  && Grandfather.ExistingInstall(0, new[] { "save.text" }), "settings");
            using (var db = new Db()) db.Upsert(ClipKind.Text, "kept", null, "Notepad", "t:kept");
            Check(Grandfather.StoredClips() == 1, "counts the store");

            var vault = new MemoryVault();
            var marker = new MemoryMarker();
            var early = new ProStore(vault, new IInstallMarker[] { marker }).Bootstrap(() => true);
            Check(early.IsPro && early.Status == ProStatus.EarlySupporter && early.StatusText == "Pro (early supporter)", early.StatusText);
            Check(vault.Saved?.Install == Grandfather.Early && marker.Value == Grandfather.Early, "kept in both places");
            Check(new ProStore(vault, new IInstallMarker[] { marker }).Bootstrap(() => false).IsPro, "kept at the next launch");

            vault = new MemoryVault();
            marker = new MemoryMarker();
            var fresh = new ProStore(vault, new IInstallMarker[] { marker }).Bootstrap(() => false);
            Check(!fresh.IsPro && fresh.StatusText == "Free" && !Tier.IsPro, "a new install starts free");
            Check(!new ProStore(vault, new IInstallMarker[] { marker }).Bootstrap(() => true).IsPro, "history made later doesn't count");
            Check(!new ProStore(new MemoryVault(), new IInstallMarker[] { marker }).Bootstrap(() => true).IsPro, "the marker remembers without the license");
            Check(new ProStore(new MemoryVault(), new IInstallMarker[] { new MemoryMarker() }, forced: true).Bootstrap(() => false).Status == ProStatus.Pro, "forced Pro");
            Check(!new ProStore(new MemoryVault(), new IInstallMarker[] { new MemoryMarker() }, forced: false).Bootstrap(() => true).IsPro, "forced free");
        }),

        ("Pro: Dodo's answers, read carefully", () =>
        {
            var dodo = new FakeDodo();
            dodo.Answers["activate"] = (201, @"{""id"": ""lki_9""}");
            var r = LicenseApi.Activate(dodo.Post, "K", "Test PC");
            Check(r.Kind == LicenseAnswer.Activated && r.Detail == "lki_9", r.ToString());
            Check(dodo.Calls[0].Url == "https://live.dodopayments.com/licenses/activate", dodo.Calls[0].Url);
            Check((string?)dodo.Calls[0].Body["license_key"] == "K" && (string?)dodo.Calls[0].Body["name"] == "Test PC", "sends the key and this PC's name");
            foreach (var (status, words) in new[] { (403, "isn't active"), (404, "wasn't found"), (422, "already on 3 computers") })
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
            Check(!ok && message.Contains("already on 3 computers") && !pro.IsPro, message);
            dodo.Answers.Remove("activate");
            (ok, message) = pro.Activate("KEY-1");
            Check(!ok && message.Contains("Couldn't reach"), message);

            dodo.Answers["activate"] = (201, @"{""id"": ""lki_1""}");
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
            Check(pro.Recheck().Contains("Pro stays on") && pro.IsPro, "a server error keeps Pro too");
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
            Check(ok && message.Contains("another computer") && !pro.IsPro, message);
            Check((string?)dodo.Calls.Last().Body["license_key_instance_id"] == "lki_1", "deactivates this PC's activation");
            Check(vault.Saved is { Key: null, Instance: null, Install: Grandfather.Fresh }, "the key is gone, the early-supporter decision stays");
            Check(pro.Recheck().Contains("Enter your license key"), "nothing to check");
        }),

        ("Pro: an early supporter with a key shows Pro, and keeps it if the key goes", () =>
        {
            var dodo = new FakeDodo();
            var pro = NewStore(dodo, () => 1_000_000, existing: true);
            Check(pro.Status == ProStatus.EarlySupporter, pro.StatusText);
            dodo.Answers["activate"] = (201, @"{""id"": ""lki_2""}");
            pro.Activate("K");
            Check(pro.Status == ProStatus.Pro, pro.StatusText);
            dodo.Answers["validate"] = (200, @"{""valid"": false}");
            pro.Recheck();
            Check(pro.IsPro && pro.Status == ProStatus.EarlySupporter, "a revoked key doesn't take an early supporter's Pro");
        }),

        ("Pro: the license file is encrypted for this Windows account", () =>
        {
            var path = Path.Combine(Paths.Dir, "pro-test.dat");
            var vault = new DpapiVault(path);
            Check(vault.Load() == null, "nothing yet");
            Check(vault.Save(new ProRecord { Install = Grandfather.Fresh, Key = "SECRET-KEY", Instance = "lki_3", Valid = true, Checked = 12.5 }), "saved");
            Check(!Encoding.UTF8.GetString(File.ReadAllBytes(path)).Contains("SECRET-KEY"), "not readable as text");
            var back = vault.Load();
            Check(back is { Key: "SECRET-KEY", Instance: "lki_3", Valid: true, Checked: 12.5, Install: Grandfather.Fresh }, back?.ToJson() ?? "null");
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
                Check(db.CountOlder(24, query: "d") == 1 && db.CountOlder(24, kind: ClipKind.Image) == 0, "with the same filters as the list");
            }
            Tier.Set(false);
            var model = new Model();
            model.Refresh();
            Check(model.Clips.Select(c => c.Text).SequenceEqual(new[] { "a", "b" }) && model.Locked == 3, $"{model.Clips.Count} shown, {model.Locked} locked");
            Check(model.Recent.Count == 2, "the peek shows the same day");
            var panel = new PanelView(model, () => new SettingsView(model, TestApp.Value));
            var row = Descendants(panel).OfType<LockedRow>().Single();
            Check(row.Visibility == Visibility.Visible, "the row shows");
            Check(Descendants(row).OfType<System.Windows.Controls.TextBlock>().Any(t => t.Text == "3 older items — Pro shows your whole week"), "and says how many");
            Check(LockedRow.Title(1) == "1 older item — Pro shows your whole week", LockedRow.Title(1));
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
            Check(Words().Contains("Free") && Words().Contains("Buy Pro — $4.99"), string.Join(" | ", Words()));
            Check(Descendants(settings).OfType<LicenseKeyEntry>().Count() == 1, "a box for the key");
            Check(Words().IndexOf("Hide bubble until needed") < Words().IndexOf("Free"), "after the other settings");
            var more = Descendants(settings).OfType<System.Windows.Controls.TextBlock>().Single(t => t.Text == "See what Pro adds");
            Click(more);
            Check(model.Upgrade == "settings", "opens the Pro page");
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
                Check(reply.Contains("Test PC is on free ClipBubble, which links one device"), reply);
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
