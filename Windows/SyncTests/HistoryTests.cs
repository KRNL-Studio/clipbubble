using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace ClipBubble.SyncTests;

/// Lists and searches give what SQLite's own LIKE gives, on any database an older version left, and changes saved
/// together stay together.
static partial class Program
{
    /// Every item whose text or source has `query`, newest first, the way versions up to 2.3.0 searched.
    static List<long> Like(Db db, string query)
    {
        var q = "%" + query.Replace(@"\", @"\\").Replace("%", @"\%").Replace("_", @"\_") + "%";
        return db.Clips(100_000).Select(c => c.Id).Where(id => db.Scalar(@"SELECT 1 FROM clips WHERE id = ? AND (text LIKE ? ESCAPE '\' OR source LIKE ? ESCAPE '\')", id, q, q) == 1).ToList();
    }

    /// Without a memory of what was deleted either, or the same texts wouldn't come back in.
    static void Empty(Db db)
    {
        db.DeleteAll();
        using var raw = new RawDb(Paths.Db);
        raw.Exec("DELETE FROM forgotten");
    }

    /// Leaves the index 2.3.0 has instead of this version's.
    const string OldIndex = "BEGIN IMMEDIATE; CREATE INDEX IF NOT EXISTS clips_created ON clips(created); DROP INDEX IF EXISTS clips_list; COMMIT";

    /// The indexes made for clips.
    static string Indexes(Db db) => string.Join(",", new[] { "clips_created", "clips_list" }.Where(i => db.Scalar("SELECT count(*) FROM sqlite_master WHERE name = ?", i) == 1));

    static string Text(Random r, int length, string letters) => string.Concat(Enumerable.Range(0, length).Select(_ => letters[r.Next(letters.Length)]));

    /// Short and long texts, with something to find at every place that's easy to get wrong.
    static void Fill(Db db)
    {
        Empty(db);
        var r = new Random(11);
        var at = DateTime.Now.AddMinutes(-1);
        void Add(string text, ClipKind kind = ClipKind.Text, string source = "Notepad") =>
            db.InsertIfMissing(kind, text, source, kind.Name() + ":" + Store.Sha(text), at = at.AddSeconds(-r.Next(3)));   // some at the same moment
        foreach (var text in new[] { "50% off", "my_file.txt", "myXfile.txt", @"C:\temp\x", "Café CAFÉ", "ISTANBUL İstanbul ıstanbul", "10 \u212A and k", "STRASSE straße", "👋 wave 👋🏽", "a", "%", "", " " })
            Add(text);
        for (var i = 0; i < 60; i++) Add(Text(r, r.Next(1, 40), "abAB é"), source: i % 9 == 0 ? "Slack" : "Notepad");
        for (var i = 0; i < 12; i++) Add(Text(r, 3000 + i * 5000, "abcdefgh ABC\n") + "needle" + i + Text(r, 200, "xyz"));
        foreach (var edge in new[] { 4096, 8192, 32768, 65536 - 5, 65536 })   // around where a text is read in pieces
            for (var by = -8; by <= 2; by += 2) Add(Text(r, edge + by, "abc ") + "Quartz" + by + Text(r, 3000, "abc "));
        Add("C:\\shots\\one.PNG", ClipKind.File);
        Add("C:\\shots\\two.txt\nC:\\shots\\three.jpeg", ClipKind.File);
        Add("C:\\shots\\png", ClipKind.File);
        Add(string.Join("\n", Enumerable.Range(0, 3000).Select(i => $"C:\\many\\file {i}.webp")), ClipKind.File);
        Check(db.Clips(100_000).Count > 100, "filled");
    }

    static readonly string[] Searches =
    {
        "a", "A", "ab", "aB ", "é", "É", "caf", "CAFÉ", "i", "İ", "k", "\u212A", "ss", "ß", "👋", "%", "_", "my_", @"\", @"\t", " ", "\n", "needle", "NEEDLE7", "needle11", "quartz", "Quartz-8", "zQUARTZ",
        "slack", "SLACK", "file 2999", "nothing has this", "abcabc", "h a", "xyzx",
    };

    static IEnumerable<(string, Action)> HistoryTests() => new (string, Action)[]
    {
        ("a UTF-8 history, like the Mac's, reads and searches the same", () =>
        {
            // First of all the tests: nothing else has the file open yet.
            using (var raw = new RawDb(Paths.Db)) raw.Exec("PRAGMA encoding = 'UTF-8'; CREATE TABLE made(x)");
            using (var db = new Db())
            {
                Fill(db);
                foreach (var q in Searches) Check(db.Clips(100_000, query: q).Select(c => c.Id).SequenceEqual(Like(db, q)), $"\"{q}\" finds the same as LIKE");
                Check(db.List(query: "needle7").Single() is { Cut: true } start && db.Whole(start)!.Text.Contains("needle7"), "a long text is cut and can be had whole");
            }
            Check(WaitFor(() => { try { foreach (var f in Directory.GetFiles(Paths.Dir, "clips.sqlite*")) File.Delete(f); return true; } catch (IOException) { return false; } }), "the next tests start a new one");
        }),

        ("a search finds what LIKE finds", () =>
        {
            using var db = new Db();
            Fill(db);
            for (var time = 1; time <= 2; time++)   // the second time it knows which letters a long text has
                foreach (var q in Searches)
                {
                    var (want, got) = (Like(db, q), db.Clips(100_000, query: q));
                    Check(got.Select(c => c.Id).SequenceEqual(want), $"\"{q}\" (time {time}): {got.Count} found, LIKE finds {want.Count}");
                }
            var r = new Random(5);
            for (var i = 0; i < 150; i++)
            {
                var q = Text(r, r.Next(1, 5), "abAB é");
                Check(db.Clips(100_000, query: q).Select(c => c.Id).SequenceEqual(Like(db, q)), $"\"{q}\"");
            }
            Check(db.Clips(query: "a").Count == Math.Min(300, Like(db, "a").Count) && db.Clips(7, query: "a").Select(c => c.Id).SequenceEqual(Like(db, "a").Take(7)), "the newest ones, up to the limit");
            db.Upsert(ClipKind.Text, "before\0after", null, "Notepad", "t:nul");
            Check(db.Clips(query: "after").Any(c => c.Text == "before\0after"), "text after a NUL is found too");
            var pictures = db.Clips(kind: ClipKind.Image).Select(c => c.Paths.Last()).ToList();
            Check(pictures.Count == 3 && pictures.All(Store.IsImagePath), "Images has the files that are pictures: " + string.Join(", ", pictures));
        }),

        ("typing on, giving up and copying meanwhile give the same results as starting over", () =>
        {
            using var db = new Db();
            using var other = new Db();
            Fill(db);
            var search = new Search(db, 20);
            void Same(string q, ClipKind? kind = null, string? source = null, double? hours = null)
            {
                var (got, want) = (search.Find(q, kind, source, hours)!, new Search(db, 20).Find(q, kind, source, hours)!);
                Check(got.SequenceEqual(want), $"\"{q}\": {got.Count} found, {want.Count} from the start");
                Check(search.Older(q, kind, source, 0.005) == new Search(db).Older(q, kind, source, 0.005), $"\"{q}\": as many older ones");
            }
            foreach (var word in new[] { "abab", "needle1", "Quartz-4", "aBBa" })
                for (var n = 1; n <= word.Length; n++) Same(word.Substring(0, n));
            Same("a", kind: ClipKind.File); Same("a"); Same("a", source: "Slack"); Same("a", hours: 0.01); Same("ab");
            for (var steps = 0; steps < 120; steps += 7)
            {
                var left = steps;
                search.Find("b", stop: () => left-- <= 0);
                left = steps;
                search.Older("b", null, null, 0.005, () => left-- <= 0);
                Same("b");
                Same("ba");
            }
            Same("a");
            other.Upsert(ClipKind.Text, "ab, from another connection", null, "Notepad", "t:other");
            Same("ab");
            db.Upsert(ClipKind.Text, "ab, from this one", null, "Notepad", "t:this");
            Same("ab");
            db.Delete(db.List(query: "ab").First().Id);
            Same("ab,");
            db.Bump("t:other", Db.Now + 1);
            Same("ab,");
        }),

        ("a list has the start of a long text, and all of it on request", () =>
        {
            using var db = new Db();
            db.DeleteAll();
            var text = new string('x', Db.Start - 1) + "👋" + new string('y', 50_000);
            db.Upsert(ClipKind.Text, text, null, "Notepad", "t:long");
            db.Upsert(ClipKind.Text, new string('z', Db.Start), null, "Notepad", "t:fits");
            var files = string.Join("\n", Enumerable.Range(0, 5000).Select(i => $"C:\\folder\\{i}.txt"));
            db.Upsert(ClipKind.File, files, null, "Explorer", "f:many");
            var list = db.List().ToDictionary(c => c.Hash);
            Check(list["t:long"] is { Cut: true } c && c.Text == new string('x', Db.Start - 1), "cut, but not through an emoji");
            Check(!list["t:fits"].Cut && list["t:fits"].Text.Length == Db.Start, "one that just fits isn't");
            Check(!list["f:many"].Cut && list["f:many"].Text == files, "files are always all there");
            Check(db.Whole(list["t:long"]) is { Cut: false } whole && whole.Text == text, "the whole text");
            Check(db.Clips().Single(c => c.Hash == "t:long").Text == text, "or straight away, for those who need it");
            db.Delete("t:long");
            Check(db.Whole(list["t:long"]) == null, "nothing once it's deleted");
        }),

        ("an existing history gets its index and loses nothing, and an older version still works on it", () =>
        {
            using (var db = new Db())
            {
                db.DeleteAll();
                Check(Indexes(db) == "clips_list", "a new history starts with it");
            }
            using (var raw = new RawDb(Paths.Db)) raw.Exec(OldIndex);
            using var history = new Db();
            Fill(history);
            var before = history.Clips(100_000);
            var stamps = history.Stamps().OrderBy(s => s.Hash).ToList();
            Check(Indexes(history) == "clips_created", "as 2.3.0 left it: " + Indexes(history));
            history.Prune();
            Check(Indexes(history) == "clips_list", "changed while cleaning up: " + Indexes(history));
            using (new Db()) Check(Indexes(history) == "clips_list", "and only once");
            Check(history.Clips(100_000).SequenceEqual(before) && history.Stamps().OrderBy(s => s.Hash).SequenceEqual(stamps), "every item is as it was");
            // What 2.3.0 does with the file: its set-up, then a copy, one again, a delete and a cleanup.
            using (var raw = new RawDb(Paths.Db))
                raw.Exec(@"PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON;
                    CREATE TABLE IF NOT EXISTS clips(
                      id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
                      file TEXT, source TEXT NOT NULL DEFAULT '', hash TEXT UNIQUE NOT NULL, created REAL NOT NULL);
                    CREATE INDEX IF NOT EXISTS clips_created ON clips(created);
                    INSERT INTO clips(kind,text,source,hash,created) VALUES('text','from 2.3.0','Notepad','t:older',(SELECT max(created) + 1 FROM clips));
                    UPDATE clips SET created = (SELECT max(created) + 1 FROM clips) WHERE hash = '" + before[5].Hash + @"';
                    DELETE FROM clips WHERE hash = '" + before[3].Hash + "'");
            var now = history.List();
            Check(now[0].Hash == before[5].Hash && now[1].Text == "from 2.3.0" && now.All(c => c.Hash != before[3].Hash), "its changes show up here in order");
            Check(Indexes(history) == "clips_created,clips_list", "with the index it expects");
            history.Prune();
            Check(Indexes(history) == "clips_list" && history.List().SequenceEqual(now), "which goes again here");
            using (var raw = new RawDb(Paths.Db)) raw.Exec("CREATE TEMP TABLE ok(x CHECK (x = 'ok')); INSERT INTO ok SELECT * FROM pragma_integrity_check");
        }),

        ("without the index everything still works, and the next cleanup makes it", () =>
        {
            using var db = new Db(wait: 50);
            Fill(db);
            using (var raw = new RawDb(Paths.Db)) raw.Exec(OldIndex);
            using (var busy = new RawDb(Paths.Db))
            {
                busy.Exec("BEGIN IMMEDIATE");   // the other program, in the middle of a write
                try { db.Prune(); } catch (InvalidOperationException) { }
                Check(db.Clips(100_000, query: "needle").Select(c => c.Id).SequenceEqual(Like(db, "needle")) && db.Stamps().Count > 100, "lists, searches and stamps go on");
                busy.Exec("COMMIT");
            }
            db.Prune();
            Check(Indexes(db) == "clips_list", "there now");
        }),

        ("two programs can make the index at once while a third reads", () =>
        {
            using var reader = new Db();
            Fill(reader);
            var count = reader.Scalar("SELECT count(*) FROM clips");
            for (var round = 0; round < 15; round++)
            {
                using (var raw = new RawDb(Paths.Db)) raw.Exec(OldIndex);
                var errors = new List<string>();
                using var together = new Barrier(3);
                var threads = new Action<Db>[] { db => db.Prune(), db => db.Prune(), db => { for (var i = 0; i < 20; i++) Check(db.List(query: "a").Count > 50, "the reader sees everything"); } }.Select(act => new Thread(() =>
                {
                    try { using var db = new Db(); together.SignalAndWait(); act(db); }
                    catch (Exception e) { lock (errors) errors.Add(e.Message); }
                })).ToList();
                threads.ForEach(t => t.Start());
                threads.ForEach(t => t.Join());
                Check(errors.Count == 0, $"round {round}: {string.Join("; ", errors)}");
                Check(reader.Scalar("SELECT count(*) FROM clips") == count && Indexes(reader) == "clips_list", $"round {round}: one index, every item");
            }
        }),

        ("two scrubs at once both finish", () =>
        {
            using var one = new Db();
            using var two = new Db();
            for (var i = 0; i < 50; i++)
            {
                one.Upsert(ClipKind.Text, "scrubbed " + i, null, "Notepad", "t:scrub" + i);
                one.Delete("t:scrub" + i);
                using var start = new Barrier(2);
                var other = Task.Run(() => { start.SignalAndWait(); return two.Scrub(); });
                start.SignalAndWait();
                var mine = one.Scrub();
                Check(other.Result && mine, "neither gives up because of the other");
            }
        }),

        ("changes saved together are all saved or none, and sync hears of them after", () =>
        {
            using var db = new Db();
            using var other = new Db();
            db.DeleteAll();
            var heard = new List<string>();
            var before = Db.Changed;
            Db.Changed = hashes => { lock (heard) heard.AddRange(hashes.Select(h => h + (other.Exists(h) ? "" : " (not saved)"))); };
            try
            {
                var failed = false;
                try { db.Together(() => { db.Upsert(ClipKind.Text, "lost", null, "Notepad", "t:lost"); throw new InvalidDataException(); }); }
                catch (InvalidDataException) { failed = true; }
                Check(failed && !db.Exists("t:lost") && heard.Count == 0, "one that fails leaves nothing, and says nothing");
                var file = Path.Combine(Paths.Images, "together.png");
                File.WriteAllText(file, "x");
                db.Upsert(ClipKind.Image, "", file, "Paint", "i:together");
                heard.Clear();
                db.Together(() =>
                {
                    db.Upsert(ClipKind.Text, "one", null, "Notepad", "t:one");
                    db.Together(() => db.Upsert(ClipKind.Text, "two", null, "Notepad", "t:two"));
                    db.Tombstone(new Stamp("i:together", Engine.Now, true));
                    Check(heard.Count == 0 && File.Exists(file) && !other.Exists("t:one"), "nothing is out before it's saved");
                }, deletes: true);
                Check(heard.SequenceEqual(new[] { "t:one", "t:two", "i:together (not saved)" }), "then all of it: " + string.Join(", ", heard));
                Check(!File.Exists(file), "with the deleted picture's file gone");
            }
            finally { Db.Changed = before; }
        }),

        ("one item that can't be saved doesn't lose the ones that came with it", () =>
        {
            using var db = new Db();
            db.DeleteAll();
            using (var raw = new RawDb(Paths.Db)) raw.Exec("CREATE TRIGGER refuse BEFORE INSERT ON clips WHEN new.hash = 't:bad' BEGIN SELECT RAISE(ABORT, 'refused'); END");
            try
            {
                var e = new Engine("Windows test");
                using var peer = new Benchmarks.BenchPeer(e, "together", Array.Empty<Stamp>());
                Entry Put(string name) => new("t:" + name, Engine.Now - 60, "text", name, "Safari", "together", None);
                peer.Send(Put("first"), Put("second"), Put("bad"), Put("third"), new Tombstone(new Stamp("t:second", Engine.Now, true)), Put("fourth"));
                Check(WaitFor(() => db.Exists("t:fourth")), "the last one is here");
                Check(db.Exists("t:first") && db.Exists("t:third") && !db.Exists("t:second") && !db.Exists("t:bad"), "so are the others: " + string.Join(", ", db.List().Select(c => c.Text)));
            }
            finally { using var raw = new RawDb(Paths.Db); raw.Exec("DROP TRIGGER refuse"); }
        }),

        ("a copy made while a new device catches up goes ahead of the rest of history", () =>
        {
            using var db = new Db();
            db.DeleteAll();
            var r = new Random(2);
            db.Together(() => { for (var i = 0; i < 3000; i++) db.InsertIfMissing(ClipKind.Text, i + " " + Text(r, 2000, "abcdefgh "), "Notepad", "t:catch up " + i, DateTime.Now.AddMinutes(-1 - i)); });
            var e = new Engine("Windows test");
            var got = new List<string>();
            using var go = new ManualResetEventSlim();
            using var peer = new Benchmarks.BenchPeer(e, "slow", Array.Empty<Stamp>(), f =>
            {
                if (f is not Entry { Hash: var hash }) return;
                lock (got) got.Add(hash);
                go.Wait(20_000);   // a slow link: nothing more is read until the copy has been made
            });
            Check(WaitFor(() => { lock (got) return got.Count > 0; }), "it started");
            db.Upsert(ClipKind.Text, "made meanwhile", null, "Notepad", "t:live");
            Thread.Sleep(300);
            go.Set();
            Check(WaitFor(() => { lock (got) return got.Distinct().Count() == 3001; }, 30), $"everything arrives in the end ({got.Count})");
            var at = got.IndexOf("t:live");
            Check(at < 1000 && got.Count == 3001, $"number {at} of {got.Count}, each once");
            Empty(db);
        }),
    };
}
