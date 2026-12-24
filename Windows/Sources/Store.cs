using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

namespace ClipBubble;

enum ClipKind { Text, Image, File }

/// One clipboard entry. For files, `Text` holds newline-separated paths.
sealed record Clip(long Id, ClipKind Kind, string Text, string? File, string Source, DateTime Created)
{
    public string Hash { get; init; } = "";
    /// When it was copied, exactly as stored (Unix seconds): sync compares these, so they never go through DateTime.
    public double Time { get; init; }
    /// The device it was copied on, for synced items; empty when copied here.
    public string Origin { get; init; } = "";
    /// Synced, but its image or files haven't come over yet.
    public bool Remote { get; init; }
    /// `Text` is only the start of a long text, as lists have it. `Db.Whole` gets the rest.
    public bool Cut { get; init; }
    public string[] Paths => Kind == ClipKind.File ? Text.Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries) : Array.Empty<string>();
    /// Null for a synced item whose bytes haven't arrived: its `Text` then holds file names, not paths.
    public string? ImagePath => Remote ? null : Kind == ClipKind.Image ? File : Paths.FirstOrDefault(Store.IsImagePath);
}

static partial class Store
{
    public static readonly string[] ImageExts = { "png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "webp", "bmp" };
    public static bool IsImagePath(string p) => ImageExts.Contains(Path.GetExtension(p).TrimStart('.').ToLowerInvariant());

    public static string Sha(byte[] d)
    {
        using var sha = SHA256.Create();
        return string.Concat(sha.ComputeHash(d).Select(b => b.ToString("x2")));
    }
    public static string Sha(string s) => Sha(Encoding.UTF8.GetBytes(s));

    public static string Name(this ClipKind k) => k.ToString().ToLowerInvariant();
    public static ClipKind? ParseKind(string? s) => s switch { "text" => ClipKind.Text, "image" => ClipKind.Image, "file" => ClipKind.File, _ => null };

    /// Writes through a temp file so a reader never sees half a file. Retries briefly if another process
    /// (the MCP server, or a second write) has the file open at that instant.
    public static void WriteAtomic(string path, byte[] data)
    {
        var tmp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        System.IO.File.WriteAllBytes(tmp, data);
        for (var i = 0; ; i++)
        {
            try
            {
                if (System.IO.File.Exists(path)) System.IO.File.Replace(tmp, path, null);
                else System.IO.File.Move(tmp, path);
                return;
            }
            catch (IOException) when (i < 10) { Thread.Sleep(20); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                try { System.IO.File.Delete(tmp); } catch (Exception x) when (x is IOException or UnauthorizedAccessException) { }   // the original error is the one to report
                throw;
            }
        }
    }

    /// Reads without blocking a writer from replacing the file at the same moment.
    public static string ReadText(string path)
    {
        using var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var r = new StreamReader(f, Encoding.UTF8);
        return r.ReadToEnd();
    }

    /// What reading a damaged, unsupported or unreadable picture throws. WIC errors that .NET doesn't map
    /// (a broken WebP, for one) arrive as COMException.
    public static bool Unreadable(Exception e) =>
        e is IOException or UnauthorizedAccessException or NotSupportedException or FormatException or ArgumentException or COMException or OutOfMemoryException;

    /// Waits (up to 2 s) while another app still has the file open for writing, like a screenshot tool saving it.
    /// A half-written picture never matches its copy.
    public static void WaitUntilWritten(string path)
    {
        for (var i = 0; i < 20; i++)
        {
            try { using (new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) return; }
            catch (IOException) when (System.IO.File.Exists(path)) { Thread.Sleep(100); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return; }
        }
    }

    /// The first `n` characters, without cutting an emoji or other surrogate pair in half.
    public static string Head(string s, int n) => s.Length <= n ? s : s.Substring(0, char.IsHighSurrogate(s[n - 1]) ? n - 1 : n);

    public static Stream OpenShared(string path) => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);

}

/// Unexpected errors go to errors.log in the data folder instead of vanishing (or closing the app).
static class Log
{
    public static void Error(Exception e)
    {
        try
        {
            var path = Path.Combine(Paths.Dir, "errors.log");
            if (System.IO.File.Exists(path) && new FileInfo(path).Length > 1_000_000) System.IO.File.Delete(path);
            System.IO.File.AppendAllText(path, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {e}{Environment.NewLine}");
        }
        catch (Exception) { }   // logging must never be the thing that fails
    }
}

static class Paths
{
    /// `CLIPBUBBLE_HOME` moves everything (tests use it; it also makes a portable copy possible).
    public static readonly string Dir = Environment.GetEnvironmentVariable("CLIPBUBBLE_HOME") is { Length: > 0 } home
        ? home : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ClipBubble");
    public static readonly string Images = Path.Combine(Dir, "images");
    public static readonly string Db = Path.Combine(Dir, "clips.sqlite");
}

/// SQLite store shared by the app (writer) and the MCP server (reader). Uses the SQLite that ships with Windows.
sealed partial class Db : IDisposable
{
    public static readonly double Retention = 7 * 24 * 3600;
    readonly IntPtr h;

    public Db(int wait = 3000)
    {
        Directory.CreateDirectory(Paths.Images);
        try
        {
            if (sqlite3_open16(Paths.Db, out h) != 0) throw new IOException("Can't open " + Paths.Db);
            sqlite3_busy_timeout(h, wait);
            SetUp();
        }
        catch
        {
            // Nobody gets to dispose a Db that never opened, and one left halfway through an update keeps the file locked.
            Dispose();
            throw;
        }
    }

    void SetUp()
    {
        Script("set up", @"
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS clips(
              id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
              file TEXT, source TEXT NOT NULL DEFAULT '', hash TEXT UNIQUE NOT NULL, created REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS forgotten(hash TEXT PRIMARY KEY, at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT NOT NULL, os TEXT NOT NULL DEFAULT '');");
        if (Scalar("PRAGMA user_version") < 1) Update();
        // One from before this index is changed over by Index().
        if (!Has("clips_created")) Script("set up", ListIndex + ";");
    }

    const string ListIndex = "CREATE INDEX IF NOT EXISTS clips_list ON clips(created, id, kind, source, hash, origin, remote)";

    void Update()
    {
        // Another connection may have finished the update while this one waited for the write lock, so look again.
        Script("update", "BEGIN IMMEDIATE;");
        // The same columns as the Mac's: where a synced item came from, and whether its bytes are still there.
        if (Scalar("PRAGMA user_version") < 1)
            Script("update", @"
                ALTER TABLE clips ADD COLUMN origin TEXT NOT NULL DEFAULT '';
                ALTER TABLE clips ADD COLUMN remote INTEGER NOT NULL DEFAULT 0;
                PRAGMA user_version = 1;");
        Script("update", "COMMIT;");
    }

    bool Has(string name) => Scalar("SELECT 1 FROM sqlite_master WHERE name = ?", name) == 1;

    void Script(string what, string sql)
    {
        if (sqlite3_exec(h, Encoding.UTF8.GetBytes(sql + "\0"), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero) != 0)
            throw new IOException($"Can't {what} {Paths.Db}: " + Marshal.PtrToStringUni(sqlite3_errmsg16(h)));
    }

    /// Called with the hashes of every insert, bump or delete, from any Db in this process. Sync sets it.
    public static Action<IReadOnlyList<string>>? Changed;
    static void Notify(IReadOnlyList<string> hashes) { if (hashes.Count > 0) Changed?.Invoke(hashes); }

    public void Dispose()
    {
        lock (ready) { foreach (var s in ready.Values) sqlite3_finalize(s); ready.Clear(); }
        sqlite3_close_v2(h);
    }

    /// Deleted text also lives on in the write-ahead log, and in pages freed before `secure_delete` was on. The first
    /// call rewrites the file once to drop those. Every call folds the log into the database and empties it.
    /// False when another connection was in the way: a later call catches up.
    public bool Scrub()
    {
        if (Scalar("PRAGMA user_version") == 1)
            try
            {
                Run("VACUUM");
                // Only if it's still that version: another process may have been changing the file meanwhile.
                Together(() => { if (Scalar("PRAGMA user_version") == 1) Run("PRAGMA user_version = 2"); });
            }
            catch (InvalidOperationException) { }
        const string sql = "PRAGMA wal_checkpoint(TRUNCATE)";
        for (var clock = Stopwatch.StartNew(); ; Thread.Sleep(20))
        {
            var s = Prepare(sql);
            try { if (sqlite3_step(s) == SQLITE_ROW && sqlite3_column_int64(s, 0) == 0) return true; }
            finally { Done(sql, s); }
            // SQLite waits for a reader or a writer, but gives up at once when another connection is doing this too.
            if (clock.ElapsedMilliseconds >= 1000) return false;
        }
    }

    static int scrubPending;

    /// Soon after a delete, once for a run of them, away from the thread that asked.
    static void ScrubSoon(double seconds = 1)
    {
        if (System.Threading.Interlocked.Exchange(ref scrubPending, 1) == 1) return;
        System.Threading.Tasks.Task.Delay(TimeSpan.FromSeconds(seconds)).ContinueWith(_ =>
        {
            System.Threading.Interlocked.Exchange(ref scrubPending, 0);
            if (!File.Exists(Paths.Db)) return;
            var done = false;
            // A short wait, so a scrub stuck behind a reader never holds up a copy being saved.
            try { using var db = new Db(wait: 1000); done = db.Scrub(); }
            catch (Exception e) when (e is IOException or InvalidOperationException or UnauthorizedAccessException) { }
            if (!done && seconds < 600) ScrubSoon(seconds * 4);
        });
    }

    public static double Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;

    /// Statements to use again: reading the SQL takes longer than most of them run for.
    readonly Dictionary<string, IntPtr> ready = new();

    IntPtr Prepare(string sql, params object?[] args)
    {
        IntPtr s;
        lock (ready)
            if (ready.TryGetValue(sql, out s)) ready.Remove(sql);   // out while it's used, so the same SQL inside its own loop gets another
        if (s == IntPtr.Zero && sqlite3_prepare16_v2(h, sql, -1, out s, IntPtr.Zero) != 0) throw new InvalidOperationException(Marshal.PtrToStringUni(sqlite3_errmsg16(h)) + "\n" + sql);
        for (var i = 0; i < args.Length; i++)
        {
            var idx = i + 1;
            switch (args[i])
            {
                case string v: sqlite3_bind_text16(s, idx, v, v.Length * 2, Transient); break;   // explicit length keeps text after a NUL
                case double v: sqlite3_bind_double(s, idx, v); break;
                case long v: sqlite3_bind_int64(s, idx, v); break;
                case int v: sqlite3_bind_int64(s, idx, v); break;
                default: sqlite3_bind_null(s, idx); break;
            }
        }
        return s;
    }

    void Done(string sql, IntPtr s)
    {
        sqlite3_reset(s);
        sqlite3_clear_bindings(s);   // a text to save is copied in there
        lock (ready)
            if (ready.Count < 40 && !ready.ContainsKey(sql)) { ready[sql] = s; return; }
        sqlite3_finalize(s);
    }

    /// Throws when SQLite reports an error (a database still locked after the 3 s busy timeout, a full disk),
    /// so a failed write is never mistaken for a saved clip.
    void Run(string sql, params object?[] args)
    {
        var s = Prepare(sql, args);
        try { Check(sqlite3_step(s)); }
        finally { Done(sql, s); }
    }

    void Check(int rc)
    {
        if (rc != SQLITE_ROW && rc != SQLITE_DONE) throw new InvalidOperationException("SQLite: " + Marshal.PtrToStringUni(sqlite3_errmsg16(h)));
    }

    static string Column(IntPtr s, int i) => sqlite3_column_text16(s, i) is var p && p != IntPtr.Zero ? Marshal.PtrToStringUni(p, sqlite3_column_bytes16(s, i) / 2) : "";
    static DateTime Local(double time) => DateTimeOffset.FromUnixTimeMilliseconds((long)(time * 1000)).LocalDateTime;

    List<T> Read<T>(string sql, Func<IntPtr, T> row, params object?[] args)
    {
        var s = Prepare(sql, args);
        try
        {
            var output = new List<T>();
            int rc;
            while ((rc = sqlite3_step(s)) == SQLITE_ROW) output.Add(row(s));
            Check(rc);
            return output;
        }
        finally { Done(sql, s); }
    }

    /// One column of every row that has something in it.
    List<string> Strings(string sql, params object?[] args) =>
        Read(sql, s => sqlite3_column_type(s, 0) == SQLITE_NULL ? null : Column(s, 0), args).OfType<string>().ToList();

    /// Whole items. The columns after `text` are stored after it, so each of these reads through all of a long one:
    /// lists and checks that don't need the text have their own queries.
    List<Clip> Select(string tail, params object?[] args) =>
        Read("SELECT id,kind,text,file,source,created,hash,origin,remote FROM clips " + tail, s =>
        {
            if (Store.ParseKind(Column(s, 1)) is not { } kind) return null;
            var time = sqlite3_column_double(s, 5);
            return new Clip(sqlite3_column_int64(s, 0), kind, Column(s, 2), sqlite3_column_type(s, 3) == SQLITE_NULL ? null : Column(s, 3), Column(s, 4), Local(time))
                { Time = time, Hash = Column(s, 6), Origin = Column(s, 7), Remote = sqlite3_column_int64(s, 8) != 0 };
        }, args).OfType<Clip>().ToList();

    /// Inserts a clip, or moves an identical existing one to the top. `keepSource` is for ClipBubble's own writes
    /// (a picked clip, an agent's clipboard_set): a known clip keeps its source, a new one gets `source`.
    public void Upsert(ClipKind kind, string text, string? file, string source, string hash, bool keepSource = false)
    {
        Run(@"INSERT INTO clips(kind,text,file,source,hash,created) VALUES(?,?,?,?,?,?)
              ON CONFLICT(hash) DO UPDATE SET created=excluded.created,
                source=CASE WHEN clips.source IN ('Screenshot', 'Downloads') OR ?7 THEN clips.source ELSE excluded.source END",
            kind.Name(), text, file, source, hash, Now, keepSource ? 1 : 0);
        Follow(new[] { hash });
    }

    /// Adds a clip with its own timestamp, leaving any existing identical clip untouched, unless it was deleted
    /// (here or on a linked device) after that time.
    public void InsertIfMissing(ClipKind kind, string text, string source, string hash, DateTime created)
    {
        var at = new DateTimeOffset(created).ToUnixTimeMilliseconds() / 1000.0;
        Run(@"INSERT OR IGNORE INTO clips(kind,text,source,hash,created)
              SELECT ?,?,?,?,? WHERE NOT EXISTS (SELECT 1 FROM forgotten WHERE hash = ?4 AND at >= ?5)",
            kind.Name(), text, source, hash, at);
        if (sqlite3_changes(h) > 0) Follow(new[] { hash });
    }

    /// Switched-off categories stay hidden here too, so an agent can't fetch them by id.
    public Clip? Clip(long id) => Select("WHERE id = ?" + Prefs.HiddenSql, id).FirstOrDefault();

    public bool Exists(string hash) => Scalar("SELECT 1 FROM clips WHERE hash = ?", hash) == 1;

    /// Whether it's synced but its bytes haven't come over yet.
    public bool Waiting(string hash) => Scalar("SELECT remote FROM clips WHERE hash = ?", hash) == 1;

    /// When the newest item was copied; 0 for an empty history.
    public double Newest() => Read("SELECT created FROM clips WHERE created >= ?" + Prefs.HiddenSql + " ORDER BY created DESC LIMIT 1", s => sqlite3_column_double(s, 0), Now - Retention).FirstOrDefault();

    /// Any clip by hash, switched-off categories included: sync needs to know what's stored.
    public Clip? ByHash(string hash) => Select("WHERE hash = ?", hash).FirstOrDefault();

    public void Delete(string hash) => DeleteWhere("WHERE hash = ?", hash);
    public void Delete(long id) => DeleteWhere("WHERE id = ?", id);
    public void DeleteAll()
    {
        DeleteWhere("");
        try { Directory.Delete(Path.Combine(Paths.Dir, "incoming"), true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    /// Drops everything older than the 7-day retention window, and deletes no device needs to hear about any more.
    public void Prune()
    {
        Index();
        DeleteWhere("WHERE created < ?", forget: false, Now - Retention);
        Run("DELETE FROM forgotten WHERE at < ?", Now - Retention - 86400);
        Sweep(DateTime.UtcNow.AddSeconds(-Retention));
        ScrubSoon();
    }

    /// Everything a list, a count or sync asks about an item except its text, so those don't read through the long ones.
    /// Made here, away from the UI thread: an existing history is read once to build it. ClipBubble works the same without
    /// it, only slower, so when it can't be made (a full disk, or another process busy writing) the next start tries again.
    /// It does the work of clips_created too, which every copy would otherwise also be written to. An older version that
    /// opens the file makes that one again.
    void Index()
    {
        if (!Has("clips_created")) return;
        try
        {
            Together(() =>
            {
                Run(ListIndex);
                Run("DROP INDEX IF EXISTS clips_created");
            });
        }
        catch (InvalidOperationException) { }
    }

    /// Downloads cut off and never resumed, and images with no row. Only ones older than the window, so a capture or a
    /// transfer in progress is safe.
    void Sweep(DateTime cutoff)
    {
        var kept = new HashSet<string>(Strings("SELECT file FROM clips WHERE file IS NOT NULL").Select(f => Path.GetFileName(f)));
        foreach (var dir in new[] { Paths.Images, Path.Combine(Paths.Dir, "incoming") })
        {
            if (!Directory.Exists(dir)) continue;
            foreach (var f in Directory.GetFiles(dir))
            {
                if (kept.Contains(Path.GetFileName(f)) || File.GetLastWriteTimeUtc(f) >= cutoff) continue;
                try { File.Delete(f); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
            }
        }
    }

    void DeleteWhere(string where, params object?[] args) => DeleteWhere(where, forget: true, args);

    /// Rows go first and files after, so a delete that fails (a locked database) never leaves a row without its image.
    /// A delete is recorded with its time, so folders don't re-import it and linked devices hear about it. Recording
    /// and deleting happen together or not at all.
    void DeleteWhere(string where, bool forget, params object?[] args)
    {
        var gone = Gone(where, args);
        if (gone.Count == 0) return;
        Together(() =>
        {
            if (forget) Run("INSERT OR REPLACE INTO forgotten(hash, at) SELECT hash, ? FROM clips " + where, new object?[] { Now }.Concat(args).ToArray());
            Run("DELETE FROM clips " + where, args);
        }, deletes: true);
        Follow(forget ? gone.Select(c => c.Hash).ToList() : new(), gone);
    }

    /// What a delete is about to remove. Only pictures have a file.
    List<(string Hash, string? File)> Gone(string where, params object?[] args) =>
        Read("SELECT hash, CASE kind WHEN 'image' THEN file END FROM clips " + where, s => (Column(s, 0), sqlite3_column_type(s, 1) == SQLITE_NULL ? null : (string?)Column(s, 1)), args);

    /// Saves what `act` writes all together, or none of it. A copy is safe from a crash as soon as it's saved, and from a
    /// power cut a moment later; a delete waits for the disk, so nothing deleted comes back.
    public void Together(Action act, bool deletes = false)
    {
        if (saving != null) { act(); return; }   // part of a bigger one already
        var done = saving = new();
        try
        {
            if (deletes) Script("update", "PRAGMA synchronous=FULL;");
            Run("BEGIN IMMEDIATE");
            try { act(); Run("COMMIT"); }
            catch
            {
                try { Run("ROLLBACK"); } catch (InvalidOperationException) { }   // the original error is the one to report
                throw;
            }
        }
        finally
        {
            saving = null;
            if (deletes) Script("update", "PRAGMA synchronous=NORMAL;");
        }
        Follow(done.Changed, done.Gone);
    }

    /// What has changed while several changes are being saved together.
    sealed class Changes { public readonly List<string> Changed = new(); public readonly List<(string Hash, string? File)> Gone = new(); }
    Changes? saving;

    /// What comes after a change, once it's saved: deleted pictures and the log are cleared, and sync hears of it.
    void Follow(IReadOnlyList<string> changed, List<(string Hash, string? File)>? gone = null)
    {
        if (saving != null)
        {
            saving.Changed.AddRange(changed);
            if (gone != null) saving.Gone.AddRange(gone);
            return;
        }
        if (gone?.Count > 0) { RemoveFiles(gone); ScrubSoon(); }
        Notify(changed);
    }

    // MARK: Sync

    public long Scalar(string sql, params object?[] args)
    {
        var s = Prepare(sql, args);
        try { return sqlite3_step(s) == SQLITE_ROW ? sqlite3_column_int64(s, 0) : 0; }
        finally { Done(sql, s); }
    }

    /// Moves whenever another connection commits.
    public long DataVersion() => Scalar("PRAGMA data_version");

    List<Stamp> StampRows(string sql, params object?[] args) =>
        Read(sql, s => new Stamp(Column(s, 0), sqlite3_column_double(s, 1), sqlite3_column_int64(s, 2) == 1), args);

    /// Every item and delete of the last 7 days, the newest of each. `includingWaiting: false` leaves out synced
    /// items whose bytes haven't arrived, so peers offer them again.
    public List<Stamp> Stamps(bool includingWaiting = true)
    {
        var cutoff = Now - Retention;
        var best = new Dictionary<string, Stamp>();
        foreach (var st in StampRows($@"SELECT hash, created, 0 FROM clips WHERE created >= ?{(includingWaiting ? "" : " AND remote = 0")}{Prefs.HiddenSql}
                                       UNION ALL SELECT hash, at, 1 FROM forgotten WHERE at >= ?", cutoff, cutoff))
            if (st.Beats(best.TryGetValue(st.Hash, out var b) ? b : null)) best[st.Hash] = st;
        return best.Values.ToList();
    }

    public Stamp? Stamp(string hash)
    {
        Stamp? best = null;
        foreach (var st in StampRows("SELECT hash, created, 0 FROM clips WHERE hash = ? UNION ALL SELECT hash, at, 1 FROM forgotten WHERE hash = ?", hash, hash))
            if (st.Beats(best)) best = st;
        return best;
    }

    /// Whether a category that's switched off would hide it.
    public bool Allowed(string kind, string source) =>
        Scalar("SELECT 1 FROM (SELECT ? AS kind, ? AS source) WHERE 1" + Prefs.HiddenSql, kind, source) == 1;

    /// A synced item. Files and images arrive later, so it starts as `remote` with just the names.
    public void Insert(Entry e, string origin)
    {
        Run(@"INSERT INTO clips(kind,text,source,hash,created,origin,remote) VALUES(?,?,?,?,?,?,?)
              ON CONFLICT(hash) DO UPDATE SET created = max(created, excluded.created)",
            e.Kind, e.Kind == "image" ? "" : e.Text, e.Source, e.Hash, e.Time, origin, e.Blobs.Count > 0 ? 1 : 0);
        Follow(new[] { e.Hash });
    }

    public void Bump(string hash, double to)
    {
        Run("UPDATE clips SET created = ? WHERE hash = ? AND created < ?", to, hash, to);
        Follow(new[] { hash });
    }

    /// A delete from another device. Only removes what was copied before it.
    public void Tombstone(Stamp st)
    {
        var gone = Gone("WHERE hash = ? AND created <= ?", st.Hash, st.Time);
        Together(() =>
        {
            Run("DELETE FROM clips WHERE hash = ? AND created <= ?", st.Hash, st.Time);
            Run("INSERT INTO forgotten(hash, at) VALUES(?, ?) ON CONFLICT(hash) DO UPDATE SET at = max(at, excluded.at)", st.Hash, st.Time);
        }, deletes: true);
        Follow(new[] { st.Hash }, gone);
    }

    /// A synced item's bytes arrived: an image's file, or the files' new paths.
    public void Received(string hash, string? file = null, string? text = null)
    {
        if (text != null) Run("UPDATE clips SET remote = 0, text = ? WHERE hash = ?", text, hash);
        else Run("UPDATE clips SET remote = 0, file = ? WHERE hash = ?", file, hash);
        Follow(new[] { hash });
    }

    /// Whether this was news: a device not seen before, or one with a new name.
    public bool SaveDevice(string id, string name, string os)
    {
        Run(@"INSERT INTO devices(id,name,os) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, os=excluded.os
              WHERE name != excluded.name OR os != excluded.os", id, name, os);
        return sqlite3_changes(h) > 0;
    }

    public List<DeviceInfo> Devices() => Read("SELECT id, name, os FROM devices", s => new DeviceInfo(Column(s, 0), Column(s, 1), Column(s, 2)));

    public Dictionary<string, string> DeviceNames() => Devices().ToDictionary(d => d.Id, d => d.Name);

    /// ClipBubble 1.3.0 for Windows kept removed screenshots and downloads in forgotten.json. They move into
    /// `forgotten` once, with when they were removed: each path it listed, and everything in `folders` (the screenshot
    /// and Downloads folders, watched or not) added before its last Clear all. False while the file, or one of those
    /// folders, can't be read, so the folder import waits rather than bringing those files back.
    public bool ImportLegacyForgotten(IEnumerable<string?> folders)
    {
        try { return MoveLegacyForgotten(folders); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }   // tried again next time
    }

    bool MoveLegacyForgotten(IEnumerable<string?> folders)
    {
        var json = Path.Combine(Paths.Dir, "forgotten.json");
        if (!System.IO.File.Exists(json)) return true;
        Dictionary<string, object?> old;
        try { old = Json.Object(Store.ReadText(json)) ?? new(); }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException) { old = new(); }   // not JSON: nothing to keep
        static double Seconds(object? ms)
        {
            try { return ms == null ? 0 : Convert.ToDouble(ms, System.Globalization.CultureInfo.InvariantCulture) / 1000; }
            catch (Exception e) when (e is FormatException or InvalidCastException or OverflowException) { return 0; }
        }
        var clearedAt = Seconds(old.GetValueOrDefault("ClearedAt"));
        static double Added(string path) => new DateTimeOffset(System.IO.File.GetCreationTime(path)).ToUnixTimeMilliseconds() / 1000.0;
        // 1.3.0 let a file saved at a removed path later come back in; one already there now still does.
        var removed = (old.GetValueOrDefault("Files") as Dictionary<string, object?> ?? new())
            .Select(p => (Path: p.Key, At: Seconds(p.Value) is > 0 and var at ? at : Now))
            .Where(p => !System.IO.File.Exists(p.Path) || Added(p.Path) <= p.At)
            .ToDictionary(p => p.Path, p => p.At);
        // A folder that isn't there (an unplugged drive) keeps the file around, so the Clear all still covers it once it
        // is, until that Clear all is older than anything the import looks at.
        var missing = false;
        if (clearedAt > 0)
            foreach (var folder in folders.Where(f => f != null))
            {
                if (!Directory.Exists(folder)) { missing = true; continue; }
                foreach (var entry in new DirectoryInfo(folder!).EnumerateFileSystemInfos())
                    if (new DateTimeOffset(entry.CreationTime).ToUnixTimeMilliseconds() / 1000.0 <= clearedAt && !removed.ContainsKey(entry.FullName))
                        removed[entry.FullName] = clearedAt;
            }
        Together(() =>
        {
            foreach (var r in removed) Run("INSERT OR REPLACE INTO forgotten(hash, at) VALUES(?, ?)", "f:" + Store.Sha(r.Key), r.Value);
            Follow(removed.Keys.Select(path => "f:" + Store.Sha(path)).ToList());
        });
        if (!missing || clearedAt < Now - Retention)
            try { System.IO.File.Delete(json); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }   // its rows are in; deleting is tried again next time
        return true;
    }

    /// Only our own copies of images are deleted, never a screenshot or download the clip points at.
    static void RemoveFiles(IEnumerable<(string Hash, string? File)> clips)
    {
        foreach (var c in clips)
            if (c.File is { } f && Path.GetDirectoryName(f) == Paths.Images) try { System.IO.File.Delete(f); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    const int SQLITE_ROW = 100, SQLITE_DONE = 101, SQLITE_NULL = 5;
    static readonly IntPtr Transient = new(-1);
    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_open16(string path, out IntPtr db);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_close_v2(IntPtr db);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_busy_timeout(IntPtr db, int ms);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_exec(IntPtr db, byte[] sql, IntPtr cb, IntPtr arg, IntPtr err);
    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_prepare16_v2(IntPtr db, string sql, int bytes, out IntPtr stmt, IntPtr tail);
    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_bind_text16(IntPtr s, int i, string v, int bytes, IntPtr destructor);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_bind_double(IntPtr s, int i, double v);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_bind_int64(IntPtr s, int i, long v);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_bind_null(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_step(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_reset(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_clear_bindings(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_finalize(IntPtr s);
    [DllImport("winsqlite3.dll")] static extern long sqlite3_column_int64(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern double sqlite3_column_double(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern IntPtr sqlite3_column_text16(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_column_type(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_column_bytes16(IntPtr s, int i);
    [DllImport("winsqlite3.dll")] static extern IntPtr sqlite3_errmsg16(IntPtr db);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_changes(IntPtr db);
}

/// What gets saved, plus the app's other settings (the Mac keeps these in UserDefaults).
/// Off means a category isn't captured and existing items are hidden everywhere, MCP included.
static class Prefs
{
    public sealed record Category(string Key, string Title, string Icon, string? Detail, string Sql);

    /// Windows has no Universal Clipboard, so the Mac's iPhone category has no switch here.
    public static readonly Category[] Categories =
    {
        new("text", "Copied text", "\uE8E4", null, "kind = 'text' AND source <> 'iPhone'"),
        new("images", "Copied images", "\uEB9F", null, "kind = 'image' AND source <> 'iPhone'"),
        new("files", "Copied files", "\uE8A5", "Files you copy in File Explorer", "kind = 'file' AND source NOT IN ('Screenshot', 'Downloads', 'iPhone')"),
        new("screenshots", "Screenshots", "\uE722", "Every new screenshot, even ones you don't copy", "source = 'Screenshot'"),
        new("downloads", "Recent downloads", "\uE896", "New files in your Downloads folder", "source = 'Downloads'"),
    };

    static readonly string File = Path.Combine(Paths.Dir, "prefs.json");
    static volatile Dictionary<string, object?> values = Load() ?? new();   // swapped whole; read from the writer thread too

    /// Null when the file can't be read right now; a missing file means defaults.
    static Dictionary<string, object?>? Load()
    {
        if (!System.IO.File.Exists(File)) return new();
        try { return Json.Object(Store.ReadText(File)) ?? new(); }
        catch (Exception e) when (e is IOException or ArgumentException or InvalidOperationException or UnauthorizedAccessException) { return null; }
    }

    /// The MCP server calls this before each query so it sees switches flipped in the running app. If the file
    /// can't be read, the last known switches stay, so a hidden category never briefly reappears.
    public static void Reload() => values = Load() ?? values;

    public static IEnumerable<string> Keys => values.Keys;

    public static T Get<T>(string key, T fallback) => values.TryGetValue(key, out var v) && v is T t ? t : fallback;

    /// Copy, save, then swap: the capture thread may be reading `values`, and memory only changes once the file has.
    public static void Set(string key, object? value)
    {
        var next = new Dictionary<string, object?>(values);
        if (value == null) next.Remove(key); else next[key] = value;
        Directory.CreateDirectory(Paths.Dir);
        Store.WriteAtomic(File, Encoding.UTF8.GetBytes(Json.Write(next)));
        values = next;
    }

    public static bool On(string key) => Get("save." + key, true);
    public static void SetOn(string key, bool on) => Set("save." + key, on);
    public static string HiddenSql => string.Concat(Categories.Where(c => !On(c.Key)).Select(c => $" AND NOT ({c.Sql})"));
}
