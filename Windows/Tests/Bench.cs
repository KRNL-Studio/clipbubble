using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace ClipBubble.Benchmarks;

/// `--bench [clips…]` on either test program: times the store and sync on a made-up history, never a real one.
/// Built into both, so the same numbers come from .NET Framework with Windows' SQLite and from .NET 10 anywhere.
/// `--only <text>` runs the items whose name contains it.
static class Bench
{
    public static readonly int[] Sizes = { 300, 3_000, 20_000 };
    static readonly List<(string Name, int Clips, double Median, double Worst, long Kb)> results = new();
    static string only = "";

    public static int Run(string[] args, Action<int>? more = null, Func<int, byte[]>? picture = null)
    {
        var sizes = new List<int>();
        for (var i = 1; i < args.Length; i++)
            if (args[i] == "--only" && i + 1 < args.Length) only = args[++i];
            else if (int.TryParse(args[i], out var n)) sizes.Add(n);
        using (new Db()) Console.WriteLine($"SQLite {History.Text("SELECT sqlite_version()")}, {RuntimeInformation.FrameworkDescription}, {RuntimeInformation.OSDescription.Trim()}, {Environment.ProcessorCount} cores");
        Codecs();
        foreach (var n in sizes.Count > 0 ? sizes.ToArray() : Sizes)
        {
            History.Make(n, picture);
            Store(n);
            Sync(n);
            more?.Invoke(n);
        }
        return 0;
    }

    /// Runs `act` until there are enough samples to trust the median, and prints it with the worst one.
    public static void Time(string name, int clips, Action act, int runs = 15, Action? before = null, double budget = 4)
    {
        if (name.IndexOf(only, StringComparison.OrdinalIgnoreCase) < 0) return;
        before?.Invoke();
        act();   // the first run compiles the code and fills caches
        var times = new List<double>();
        var all = Stopwatch.StartNew();
        long allocated = 0;
        for (var i = 0; i < runs && (i < 3 || all.Elapsed.TotalSeconds < budget); i++)
        {
            before?.Invoke();
            var had = Allocated();
            var t = Stopwatch.GetTimestamp();
            act();
            times.Add((Stopwatch.GetTimestamp() - t) * 1000.0 / Stopwatch.Frequency);
            allocated += Allocated() - had;
        }
        Report(name, clips, times, allocated / times.Count);
    }

    public static void Report(string name, int clips, List<double> times, long allocated = 0)
    {
        if (name.IndexOf(only, StringComparison.OrdinalIgnoreCase) < 0) return;
        var sorted = times.OrderBy(x => x).ToList();
        results.Add((name, clips, sorted[sorted.Count / 2], sorted[sorted.Count - 1], allocated / 1024));
        var r = results[results.Count - 1];
        Console.WriteLine($"{r.Clips,6} | {r.Name,-52} | {r.Median,10:0.000} ms | worst {r.Worst,10:0.000} ms | {r.Kb,9:n0} KB");
    }

    public static void Note(string name, int clips, string value)
    {
        if (name.IndexOf(only, StringComparison.OrdinalIgnoreCase) >= 0) Console.WriteLine($"{clips,6} | {name,-52} | {value}");
    }

    static long Allocated()
    {
#if NETFRAMEWORK
        AppDomain.MonitoringIsEnabled = true;
        return AppDomain.CurrentDomain.MonitoringTotalAllocatedMemorySize;
#else
        return GC.GetTotalAllocatedBytes();
#endif
    }

    // MARK: Store

    static void Store(int n)
    {
        using var db = new Db();
        using var other = new Db();   // the app writes on one connection and reads on another
        db.Prune();   // what every start does first
        Time("open the store", n, () => { using var d = new Db(); });
        Time("list: newest 300", n, () => db.List());
        Time("list: the bubble's newest 3", n, () => db.List(limit: 3));
        Time("count what free hides (24 h)", n, () => db.CountOlder(24));
        foreach (var (what, q) in new[] { ("common word", "the"), ("rare word", History.Rare), ("no match", "qqzzxxv") })
            Time("search: " + what, n, () => db.List(query: q));
        Time("search: files + rare word", n, () => db.List(kind: ClipKind.File, query: History.Rare));
        Time("search: images", n, () => db.List(kind: ClipKind.Image));
        Time("search: rare word + count what free hides", n, () => { db.List(query: History.Rare, sinceHours: 24); db.CountOlder(24, query: History.Rare); });
        // Someone typing: every prefix is a search of its own.
        Time($"search: typing \"{History.Rare}\", all {History.Rare.Length} keys", n, () => { using var typed = new Typing(db); for (var i = 1; i <= History.Rare.Length; i++) typed.Key(History.Rare.Substring(0, i)); });

        var next = 0;
        string Fresh() => $"a fresh copy {n} {next++}";
        Time("copy: save a short text", n, () => { var t = Fresh(); db.Upsert(ClipKind.Text, t, null, "Notepad", "t:" + t); }, runs: 60);
        Time("copy: save a short text, then reload the list", n, () => { var t = Fresh(); db.Upsert(ClipKind.Text, t, null, "Notepad", "t:" + t); other.List(); });
        var big = History.BigText(new Random(9), 1_000_000);
        var from = next;
        Time("copy: save 1 MB of text", n, () => { var t = Fresh(); db.Upsert(ClipKind.Text, t + big, null, "Notepad", "t:" + t); });
        for (var i = from; i < next; i++) db.Delete($"t:a fresh copy {n} {i}");   // the rest is timed on the history as it was made
        var again = db.List(limit: 200).Select(c => c.Hash).ToList();
        Time("copy the same thing again", n, () => db.Upsert(ClipKind.Text, "same", null, "Notepad", again[next++ % again.Count], keepSource: true), runs: 60);
        Time("move an item up", n, () => db.Bump(again[next++ % again.Count], Engine.Now), runs: 60);
        Time("import a file that's already there", n, () => db.InsertIfMissing(ClipKind.File, "x", "Downloads", again[next++ % again.Count], DateTime.Now), runs: 60);
        Time("look an item up by hash", n, () => { db.Exists(again[next % again.Count]); db.Stamp(again[next++ % again.Count]); }, runs: 60);
        Time("delete an item", n, () => db.Delete("t:gone"), runs: 60, before: () => db.Upsert(ClipKind.Text, "gone", null, "Notepad", "t:gone"));
        Time("prune with nothing to drop", n, () => db.Prune(), runs: 7);
        Time("scrub the log after a delete", n, () => db.Scrub(), before: () => { db.Upsert(ClipKind.Text, "gone", null, "Notepad", "t:gone"); db.Delete("t:gone"); });

        Time("sync: every stamp (stamps)", n, () => db.Stamps());
        var stamps = db.Stamps();
        Time("sync: reconcile two equal histories", n, () => SyncRules.Reconcile(stamps, stamps));
        var summary = Codec.Encode(new Summary(stamps));
        Time("sync: encode the summary", n, () => Codec.Encode(new Summary(stamps)));
        Time("sync: decode the summary in 64 KB reads", n, () => Feed(summary));

        var before = Io.Written;
        for (var i = 0; i < 50; i++) { var t = Fresh(); db.Upsert(ClipKind.Text, t, null, "Notepad", "t:" + t); }
        Note("disk: written per short copy (50 copies)", n, $"{(Io.Written - before) / 50.0 / 1024:0.0} KB");
    }

    /// Keystrokes the way the panel searches: one searcher for as long as the panel is open.
    sealed class Typing(Db db) : IDisposable
    {
        readonly Search search = new(db);
        public void Key(string q) => search.Find(q, null, null, null);
        public void Dispose() { }
    }

    static List<Frame> Feed(byte[] data)
    {
        var reader = new FrameReader();
        var frames = new List<Frame>();
        var piece = new byte[65536];
        for (var at = 0; at < data.Length; at += piece.Length)
        {
            var count = Math.Min(piece.Length, data.Length - at);
            Buffer.BlockCopy(data, at, piece, 0, count);
            frames.AddRange(reader.Feed(piece, count));
        }
        return frames;
    }

    static void Codecs()
    {
        var data = new byte[25 << 20];
        new Random(3).NextBytes(data);
        var chunks = new List<Frame>();
        for (var at = 0; at < data.Length; at += SyncProto.ChunkSize)
        {
            var part = new byte[Math.Min(SyncProto.ChunkSize, data.Length - at)];
            Buffer.BlockCopy(data, at, part, 0, part.Length);
            chunks.Add(new Chunk("f:bench", 0, at, data.Length, part));
        }
        Time("frames: encode 25 MB of file chunks", 0, () => { foreach (var c in chunks) Codec.Encode(c); });
        var encoded = chunks.SelectMany(Codec.Encode).ToArray();
        Time("frames: decode 25 MB of file chunks", 0, () => Feed(encoded));
    }

    // MARK: Sync

    static void Sync(int n)
    {
        if (only.Length > 0 && "sync: link".IndexOf(only, StringComparison.OrdinalIgnoreCase) < 0) return;
        var engine = new Engine("Bench PC");
        engine.Start();
        var idle = new List<double>();
        Thread.Sleep(1500);
        var cpu = Io.Cpu;
        var woken = Io.Woken(10);
        Note("sync: link idle, no devices, 10 s", n, $"{(Io.Cpu - cpu).TotalMilliseconds:0} ms of CPU, {woken / 10.0:0.0} wakeups a second");

        // A new device: everything here goes to it. A ping sent along waits behind whatever the engine does first,
        // the way a copy made meanwhile would.
        GC.Collect();
        string last;
        using (var db = new Db()) last = db.Stamps(includingWaiting: false).Where(s => !s.Deleted).OrderBy(s => s.Time).Last().Hash;
        var peak = new Peak();
        using (var peer = new BenchPeer(engine, "empty", Array.Empty<Stamp>()))
        {
            var (pong, everything) = (peer.Watch(f => f is Pong), peer.Watch(f => f is Entry e && e.Hash == last));
            peer.Send(new Ping(1));
            Report("sync: link a new device, first answer to it", n, new() { pong() });
            Report("sync: link a new device, everything sent", n, new() { everything() });
            Note("sync: link a new device, extra memory at the peak", n, $"{peak.Stop() / 1024.0 / 1024:0} MB");
        }

        List<Stamp> known;
        using (var db = new Db()) known = db.Stamps(includingWaiting: false);
        using (var peer = new BenchPeer(engine, "same", known))
        {
            var turn = 0;
            foreach (var count in new[] { 1, 100, 1_000 })
            {
                var times = new List<double>();
                for (var run = 0; run < (count == 1 ? 15 : 5); run++)
                {
                    turn++;
                    var now = Engine.Now;
                    var puts = Enumerable.Range(0, count).Select(i => (Frame)new Entry($"t:from the peer {n} {turn} {i}", now - 60 + i * 0.001, "text",
                        $"item {turn} {i} from the other computer, about a line long", "Safari", "same", Array.Empty<Blob>())).ToList();
                    puts.Add(new Ping(turn));
                    var done = peer.Watch(f => f is Pong p && p.At == turn);
                    peer.Send(puts.ToArray());
                    times.Add(done());
                }
                Report($"sync: receive {count:n0} new item{(count == 1 ? "" : "s")}", n, times);
            }

            // Copies here while linked: what the engine spends on each, once the once-a-second check has seen it too.
            using var mine = new Db();
            var before = Io.Cpu;
            for (var i = 0; i < 5; i++) { mine.Upsert(ClipKind.Text, $"local {n} {i}", null, "Notepad", $"t:local {n} {i}"); Thread.Sleep(1100); }
            Note("sync: link live, CPU per copy made here", n, $"{(Io.Cpu - before).TotalMilliseconds / 5:0.0} ms");
        }
    }
}

/// Plays the other device over pipes. Frames are looked at as they come and dropped, so they don't count as the engine's memory.
sealed class BenchPeer : IDisposable
{
    readonly AnonymousPipeServerStream toEngine = new(PipeDirection.Out), fromEngine = new(PipeDirection.In);
    readonly List<(Func<Frame, bool> Match, Action Seen)> watches = new();
    readonly FrameReader reader = new();
    readonly Engine engine;
    readonly Session session;
    readonly Action<Frame>? each;

    /// `each` gets every frame as it's read; reading waits for it.
    public BenchPeer(Engine e, string device, IReadOnlyList<Stamp> summary, Action<Frame>? each = null)
    {
        engine = e;
        this.each = each;
        session = new Session(new AnonymousPipeClientStream(PipeDirection.In, toEngine.ClientSafePipeHandle),
            new AnonymousPipeClientStream(PipeDirection.Out, fromEngine.ClientSafePipeHandle), e);
        var linked = Watch(f => f is Summary);
        new Thread(Read) { IsBackground = true }.Start();
        e.Post(() => e.Begin(session));
        linked();
        Send(new Hello(SyncProto.Version, device, "Bench " + device, "macos", "2.3.0", Engine.Now), new Summary(summary));
    }

    void Read()
    {
        var buf = new byte[65536];
        try
        {
            int n;
            while ((n = fromEngine.Read(buf, 0, buf.Length)) > 0)
                foreach (var f in reader.Feed(buf, n))
                {
                    lock (watches)
                        foreach (var w in watches.Where(w => w.Match(f)).ToList()) { watches.Remove(w); w.Seen(); }
                    each?.Invoke(f);
                }
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException) { }
    }

    public void Send(params Frame[] all)
    {
        var data = all.SelectMany(Codec.Encode).ToArray();
        toEngine.Write(data, 0, data.Length);
        toEngine.Flush();
    }

    /// Starts a clock that stops at the first frame that matches. Calling the result waits for it, in milliseconds.
    public Func<double> Watch(Func<Frame, bool> match)
    {
        var clock = Stopwatch.StartNew();
        var seen = new ManualResetEventSlim();
        lock (watches) watches.Add((match, () => { clock.Stop(); seen.Set(); }));
        return () => seen.Wait(60_000) ? clock.Elapsed.TotalMilliseconds : throw new TimeoutException("the engine never answered");
    }

    public void Dispose()
    {
        engine.Post(session.Close);
        toEngine.Dispose();
    }
}

/// The most memory in use while something runs, over what was in use before it.
sealed class Peak
{
    readonly long start = Io.Memory;
    long most;
    volatile bool done;
    readonly Thread watch;

    public Peak()
    {
        most = start;
        watch = new Thread(() => { while (!done) { most = Math.Max(most, Io.Memory); Thread.Sleep(5); } }) { IsBackground = true };
        watch.Start();
    }

    public long Stop() { done = true; watch.Join(); return most - start; }
}

/// What this process costs the computer.
static class Io
{
    public static TimeSpan Cpu { get { using var p = Process.GetCurrentProcess(); return p.TotalProcessorTime; } }
    public static long Memory { get { using var p = Process.GetCurrentProcess(); return p.PrivateMemorySize64; } }

    /// Bytes this process has asked the disk to write.
    public static long Written
    {
        get
        {
            if (Path.DirectorySeparatorChar == '/')
                return File.Exists("/proc/self/io") ? long.Parse(File.ReadAllLines("/proc/self/io").First(l => l.StartsWith("wchar")).Split(' ')[1]) : 0;
            using var p = Process.GetCurrentProcess();
            return GetProcessIoCounters(p.Handle, out var c) ? (long)c.WriteBytes : 0;
        }
    }

    /// How often this process's threads are woken in the next `seconds`, or another process's.
    public static long Woken(int seconds, int pid = 0)
    {
        // A thread that ends takes its count along, so another process is looked at every second. Here that would itself count.
        var step = pid == 0 ? seconds : 1;
        var (sum, before) = (0L, Threads(pid));
        for (var t = 0; t < seconds; t += step)
        {
            Thread.Sleep(step * 1000);
            var now = Threads(pid);
            sum += now.Sum(p => p.Value - (before.TryGetValue(p.Key, out var had) && had <= p.Value ? had : 0));
            before = now;
        }
        return sum;
    }

    /// Each thread and how often it has been woken.
    static Dictionary<long, long> Threads(int pid)
    {
        var threads = new Dictionary<long, long>();
        if (Path.DirectorySeparatorChar == '/')
        {
            if (Directory.Exists("/proc/self/task"))
                foreach (var t in Directory.GetDirectories("/proc/self/task"))
                    try { threads[long.Parse(Path.GetFileName(t))] = long.Parse(File.ReadAllLines(t + "/status").First(l => l.StartsWith("voluntary")).Split('\t')[1]); }
                    catch (Exception e) when (e is IOException or InvalidOperationException) { }   // it just ended
            return threads;
        }
        if (pid == 0) using (var p = Process.GetCurrentProcess()) pid = p.Id;
        // Windows keeps each thread's context switches in the list of processes that Task Manager reads.
        for (var size = 1 << 20; ;)
        {
            var buffer = Marshal.AllocHGlobal(size);
            try
            {
                var status = NtQuerySystemInformation(5, buffer, size, out var needed);   // SystemProcessInformation
                if (status == unchecked((int)0xC0000004)) { size = needed + (1 << 16); continue; }
                if (status != 0) return threads;
                for (var at = buffer; ; at += Marshal.ReadInt32(at))
                {
                    if (Marshal.ReadIntPtr(at, 80).ToInt64() == pid)
                    {
                        for (var i = 0; i < Marshal.ReadInt32(at, 4); i++)
                            threads[Marshal.ReadInt64(at, 256 + i * 80 + 48)] = (uint)Marshal.ReadInt32(at, 256 + i * 80 + 64);
                        return threads;
                    }
                    if (Marshal.ReadInt32(at) == 0) return threads;
                }
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
    }

    struct Counters { public ulong Reads, Writes, Others, ReadBytes, WriteBytes, OtherBytes; }
    [DllImport("kernel32.dll")] static extern bool GetProcessIoCounters(IntPtr process, out Counters counters);
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int what, IntPtr buffer, int size, out int needed);
}

/// A made-up week of clipboard history, the same one every time for a given size.
static class History
{
    /// In three clips of every size, one of them long.
    public const string Rare = "zyxwort";
    static readonly string[] Words = ("the of and to in is that it for on with as this be are from at or have an not by we can if will about " +
        "your all when what there which their time up use how out many then them these so some her would make like him into has look two more write go see " +
        "number no way could people my than first water been call who oil its now find long down day did get come made may part function return const await " +
        "import class string error warning invoice meeting tomorrow address password-reset clipboard deploy branch merge review release customer order ship").Split(' ');

    public static string Line(Random r, int words)
    {
        var s = new StringBuilder();
        for (var i = 0; i < words; i++) s.Append(i == 0 ? "" : " ").Append(Words[r.Next(Words.Length)]);
        return s.ToString();
    }

    /// A log, some JSON, prose or a base64 dump, like the long things people really copy.
    public static string BigText(Random r, int length)
    {
        var s = new StringBuilder(length + 200);
        var kind = r.Next(4);
        for (var i = 0; s.Length < length; i++)
            switch (kind)
            {
                case 0: s.Append("2026-12-").Append(r.Next(10, 28)).Append("T0").Append(r.Next(10)).Append(":14:").Append(r.Next(10, 60)).Append(".").Append(r.Next(1000)).Append("Z INFO worker-").Append(r.Next(64)).Append(' ').Append(Line(r, 9)).Append('\n'); break;
                case 1: s.Append("  { \"id\": ").Append(r.Next()).Append(", \"name\": \"").Append(Line(r, 3)).Append("\", \"ok\": true, \"score\": ").Append(r.NextDouble().ToString("0.0000", System.Globalization.CultureInfo.InvariantCulture)).Append(" },\n"); break;
                case 2: s.Append(Line(r, 14)).Append(". "); break;
                default: var b = new byte[57]; r.NextBytes(b); s.Append(Convert.ToBase64String(b)).Append('\n'); break;
            }
        s.Length = length;
        return s.ToString();
    }

    /// Two in a hundred are 10 KB to 1 MB; the rest are lines, links, code, files, screenshots, downloads and pictures.
    /// Every fifth came from another device, and there's a remembered delete for every ten clips.
    /// `picture` gives the bytes of the newest hundred pictures, for timing thumbnails; the others are one byte.
    public static void Make(int n, Func<int, byte[]>? picture = null)
    {
        var shots = Path.Combine(Paths.Dir, "Screenshots");
        Directory.CreateDirectory(shots);
        foreach (var f in Directory.GetFiles(shots)) File.Delete(f);
        var pictures = 0;
        void Save(string path) => File.WriteAllBytes(path, picture != null && pictures < 100 ? picture(pictures++) : new byte[] { 1 });
        using (var db = new Db()) db.DeleteAll();
        foreach (var f in Directory.GetFiles(Paths.Images)) File.Delete(f);
        var r = new Random(n);
        var now = Engine.Now;
        sqlite3_open16(Paths.Db, out var h);
        Exec(h, "PRAGMA busy_timeout=5000");
        Exec(h, "DELETE FROM forgotten");
        Exec(h, "DELETE FROM devices");
        Exec(h, "INSERT INTO devices(id,name,os) VALUES('6F0A2C7E-5D7B-4C7D-9E55-0F6E1B2A3C4D','MacBook','macos')");
        Exec(h, "BEGIN");
        sqlite3_prepare16_v2(h, "INSERT INTO clips(kind,text,file,source,hash,created,origin,remote) VALUES(?,?,?,?,?,?,?,0)", -1, out var s, IntPtr.Zero);
        var apps = new[] { "Google Chrome", "Visual Studio Code", "Windows Terminal", "Slack", "Notepad", "Microsoft Edge" };
        for (var i = 0; i < n; i++)
        {
            // Newest first, and the last hours are left for free ClipBubble's day to have something in it.
            var at = now - 30 - i * (Db.Retention - 7200) / n;
            string kind = "text", text = "", source = apps[r.Next(apps.Length)];
            string? file = null;
            var dice = r.NextDouble();
            if (i == n / 3) text = BigText(r, 150_000) + " " + Rare + " " + BigText(r, 20_000);
            else if (i == n / 2) text = Line(r, 6) + " " + Rare;
            else if (i == n - 5) (kind, text, source) = ("file", $@"C:\Users\someone\Documents\{Rare} notes {i}.docx", "File Explorer");
            else if (i % 50 == 7) text = BigText(r, (int)(10_000 * Math.Pow(100, r.NextDouble())));
            else if (dice < 0.48) text = Line(r, r.Next(2, 40)) + " " + i;
            else if (dice < 0.56) text = $"https://example.com/{Words[r.Next(Words.Length)]}/{i}?q={r.Next()}";
            else if (dice < 0.62) text = "#" + r.Next(0x1000000).ToString("X6") + (r.Next(2) == 0 ? "" : " " + i);
            else if (dice < 0.70) text = string.Join("\n", Enumerable.Range(0, r.Next(3, 30)).Select(x => new string(' ', x % 4 * 2) + Line(r, 6) + ";")) + i;
            else if (dice < 0.80) (kind, text, source) = ("file", $@"C:\Users\someone\Documents\{Line(r, 2)} {i}.docx", "File Explorer");
            else if (dice < 0.89)
            {
                (kind, text, source) = ("file", Path.Combine(shots, $"Screenshot 2026-12-20 {i:000000}.png"), "Screenshot");
                Save(text);
            }
            else if (dice < 0.93) (kind, text, source) = ("file", $@"C:\Users\someone\Downloads\{Line(r, 2)} {i}.zip", "Downloads");
            else
            {
                kind = "image";
                file = Path.Combine(Paths.Images, Hash("i" + i + n) + ".png");
                Save(file);
            }
            Bind(s, 1, kind); Bind(s, 2, text);
            if (file == null) sqlite3_bind_null(s, 3); else Bind(s, 3, file);
            Bind(s, 4, source); Bind(s, 5, kind.Substring(0, 1) + ":" + Hash("clip" + i + " " + n));
            sqlite3_bind_double(s, 6, at); Bind(s, 7, i % 5 == 0 ? "6F0A2C7E-5D7B-4C7D-9E55-0F6E1B2A3C4D" : "");
            if (sqlite3_step(s) != 101) throw new IOException("couldn't make the history");
            sqlite3_reset(s);
        }
        sqlite3_finalize(s);
        sqlite3_prepare16_v2(h, "INSERT INTO forgotten(hash, at) VALUES(?, ?)", -1, out s, IntPtr.Zero);
        for (var i = 0; i < n / 10; i++)
        {
            Bind(s, 1, "t:" + Hash("gone" + i));
            sqlite3_bind_double(s, 2, now - r.NextDouble() * Db.Retention);
            sqlite3_step(s);
            sqlite3_reset(s);
        }
        sqlite3_finalize(s);
        Exec(h, "COMMIT");
        Exec(h, "PRAGMA wal_checkpoint(TRUNCATE)");
        sqlite3_close_v2(h);
        Bench.Note("the made-up history", n, $"{new FileInfo(Paths.Db).Length / 1024.0 / 1024:0.0} MB on disk");
    }

    static string Hash(string s) => ClipBubble.Store.Sha(s);

    public static string Text(string sql)
    {
        sqlite3_open16(Paths.Db, out var h);
        sqlite3_prepare16_v2(h, sql, -1, out var s, IntPtr.Zero);
        var text = sqlite3_step(s) == 100 ? Marshal.PtrToStringUni(sqlite3_column_text16(s, 0)) ?? "" : "";
        sqlite3_finalize(s);
        sqlite3_close_v2(h);
        return text;
    }

    static void Exec(IntPtr h, string sql)
    {
        sqlite3_prepare16_v2(h, sql, -1, out var s, IntPtr.Zero);
        sqlite3_step(s);
        sqlite3_finalize(s);
    }

    static void Bind(IntPtr s, int i, string v) => sqlite3_bind_text16(s, i, v, v.Length * 2, new IntPtr(-1));

    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_open16(string path, out IntPtr db);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_close_v2(IntPtr db);
    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_prepare16_v2(IntPtr db, string sql, int bytes, out IntPtr stmt, IntPtr tail);
    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_bind_text16(IntPtr s, int i, string v, int bytes, IntPtr destructor);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_bind_double(IntPtr s, int i, double v);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_bind_null(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_step(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_reset(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_finalize(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern IntPtr sqlite3_column_text16(IntPtr s, int i);
}
