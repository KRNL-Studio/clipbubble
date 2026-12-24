using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;

namespace ClipBubble;

// What the list shows and the search box finds. Nearly all of a history's size is a few long texts, so nothing here
// reads one it doesn't have to: a list takes only their start, and a search passes over those that can't match.

/// Finds clips for one list. Typing on continues the search instead of starting over: a longer query only matches what
/// the shorter one did, so it checks those again and goes on from where that one stopped.
sealed class Search
{
    readonly Db db;
    readonly int limit;
    Walk? shown, older;

    public Search(Db db, int limit = 300) { this.db = db; this.limit = limit; }

    /// One look through the history, newest first.
    sealed class Walk
    {
        public string Query = "";
        public (ClipKind? Kind, string? Source, string Hidden, double? Hours) Filters;
        public (long, int) Edition;
        public DateTime Began;
        public double From, To;
        public List<Clip> Found = new();
        /// The last item looked at. Items at the same moment go by id, newest first.
        public (double Time, long Id) At;
        public bool Done;
    }

    /// The newest items that match, with long texts cut. Null when `stop` said to give up; the next search still
    /// continues from there.
    public List<Clip>? Find(string query, ClipKind? kind = null, string? source = null, double? sinceHours = null, Func<bool>? stop = null)
    {
        var from = Db.Now - (sinceHours is { } h ? h * 3600 : Db.Retention);
        return Go(ref shown, query, kind, source, sinceHours, from, double.MaxValue, limit, stop) ? new(shown!.Found) : null;
    }

    /// How many items that match are from before the last `hours`. Null when `stop` said to give up.
    public long? Older(string query, ClipKind? kind, string? source, double hours, Func<bool>? stop = null)
    {
        var (from, to) = (Db.Now - Db.Retention, Db.Now - hours * 3600);
        if (query.Length == 0 && kind != ClipKind.Image) return db.Count(kind, source, from, to);
        return Go(ref older, query, kind, source, hours, from, to, int.MaxValue, stop) ? older!.Found.Count : null;
    }

    bool Go(ref Walk? walk, string query, ClipKind? kind, string? source, double? hours, double from, double to, int limit, Func<bool>? stop)
    {
        var next = new Walk { Query = Lower(query), Filters = (kind, source, Prefs.HiddenSql, hours), Edition = db.Edition, Began = DateTime.UtcNow, From = from, To = to, At = (to, long.MinValue) };
        using var texts = new Db.Texts(db);
        if (walk is { } last && last.Edition == next.Edition && last.Filters == next.Filters && next.Query.Contains(last.Query) && (next.Began - last.Began).TotalMinutes < 1)
        {
            foreach (var c in last.Found)
            {
                if (stop?.Invoke() == true) return false;
                if (next.Query == last.Query || Matches(c.Source, next.Query) || (c.Cut ? texts.Open(c.Id) && texts.Matches(next.Query, c.Kind == ClipKind.Text && texts.Long ? c.Hash : null) : Matches(c.Text, next.Query))) next.Found.Add(c);
            }
            (next.Began, next.From, next.To, next.At, next.Done) = (last.Began, last.From, last.To, last.At, last.Done);
        }
        walk = next;
        if (next.Done || next.Found.Count >= limit) return true;

        using var rows = db.Rows(kind, source, next.From, next.At.Time, texts);
        while (rows.Next())
        {
            if (stop?.Invoke() == true) return false;
            var (id, time) = (rows.Id, rows.Time);
            if (time >= next.At.Time && id >= next.At.Id) continue;   // the ones it stopped at last time
            if (rows.Kind is { } k && (kind != ClipKind.Image || k == ClipKind.Image || rows.Open() && Picture(texts.End(5)))
                && (next.Query.Length == 0 || rows.SourceMatches(next.Query) || rows.Open() && texts.Matches(next.Query, k == ClipKind.Text && texts.Long ? rows.Hash : null)))
                next.Found.Add(rows.Clip(k, cut: limit == int.MaxValue));   // a count needs no texts
            next.At = (time, id);
            if (next.Found.Count >= limit) return true;
        }
        return next.Done = true;
    }

    /// Whether a file's path, or the last of several, ends like a picture's.
    static bool Picture(string end) => end.LastIndexOf('.') is >= 0 and var dot && Store.ImageExts.Contains(end.Substring(dot + 1), StringComparer.OrdinalIgnoreCase);

    // MARK: Matching

    // Plain text, the way SQLite's LIKE compares it: A to Z match their small letters, everything else is exact.
    static char Lower(char c) => (uint)(c - 'A') < 26 ? (char)(c | 0x20) : c;
    static string Lower(string s) => string.Concat(s.Select(Lower));

    static bool Matches(string text, string query) => Matches(text.ToCharArray(), text.Length, query);

    /// Whether `query`, already in small letters, is in the first `count` characters.
    public static bool Matches(char[] text, int count, string query)
    {
        var (small, big) = (query[0], query[0] is >= 'a' and <= 'z' ? (char)(query[0] - 0x20) : query[0]);
        for (var i = 0; i <= count - query.Length; i++)
        {
            var c = text[i];
            if (c != small && c != big) continue;
            var n = 1;
            while (n < query.Length && Lower(text[i + n]) == query[n]) n++;
            if (n == query.Length) return true;
        }
        return false;
    }

    /// Which letters, pairs and threes of letters are in a long text, as a small bitmap: enough to tell that a text can't
    /// match without reading it. Made the first time a search reads a text to its end, and only kept in memory.
    public sealed class Letters
    {
        static readonly Dictionary<string, Letters> known = new();
        readonly uint[] bits;
        readonly int shift;
        uint last;   // the two letters before, across pieces
        int seen;

        /// About a bit for each character, from 1 to 16 KB.
        public Letters(int length)
        {
            var size = 13;
            while (size < 17 && 1 << size < length) size++;
            shift = 32 - size;
            bits = new uint[1 << (size - 5)];
        }

        public static Letters? Of(string hash) { lock (known) return known.TryGetValue(hash, out var l) ? l : null; }
        public void Keep(string hash) { lock (known) { if (known.Count >= 2000) known.Clear(); known[hash] = this; } }

        // Three letters pack into one number, ten bits each, the newest highest; a pair or a single letter leaves the older
        // ones out. Different letters may pack the same: that only costs a read.
        static uint Next(uint before, char c) { var l = (uint)Lower(c); return before >> 10 | ((l ^ l >> 10) & 0x3FF) << 20; }

        public void Add(char[] text, int from, int to)
        {
            var (three, n) = (last, seen);
            for (var i = from; i < to; i++)
            {
                three = Next(three, text[i]);
                Set(three >> 20 << 20);
                if (++n > 1) Set(three >> 10 << 10);
                if (n > 2) Set(three);
            }
            (last, seen) = (three, n);
        }

        void Set(uint letters) { var at = letters * 2654435761 >> shift; bits[at >> 5] |= 1u << (int)at; }
        bool Has(uint letters) { var at = letters * 2654435761 >> shift; return (bits[at >> 5] & 1u << (int)at) != 0; }

        /// False when the text can't have `query` in it.
        public bool May(string query)
        {
            uint three = 0;
            for (var i = 0; i < query.Length; i++)
            {
                three = Next(three, query[i]);
                if (query.Length == 1 ? !Has(three >> 20 << 20) : query.Length == 2 ? i == 1 && !Has(three >> 10 << 10) : i > 1 && !Has(three)) return false;
            }
            return true;
        }
    }
}

sealed partial class Db
{
    /// As much of a long text as a list needs: a row shows the first line and counts the lines.
    public const int Start = 20_000;

    /// The newest items, with long texts cut. `Whole` gets the rest.
    public List<Clip> List(int limit = 300, ClipKind? kind = null, string? source = null, string? query = null, double? sinceHours = null) =>
        new Search(this, limit).Find(query ?? "", kind, source, sinceHours)!;

    /// The same, with every text in full.
    public List<Clip> Clips(int limit = 300, ClipKind? kind = null, string? source = null, string? query = null, double? sinceHours = null) =>
        List(limit, kind, source, query, sinceHours).Select(Whole).OfType<Clip>().ToList();

    /// How many items matching these filters are kept from before the last `hours`: what free ClipBubble hides.
    public long CountOlder(double hours, ClipKind? kind = null, string? source = null, string? query = null) =>
        new Search(this).Older(query ?? "", kind, source, hours)!.Value;

    /// `c` with all of its text; null when it has been deleted since.
    public Clip? Whole(Clip c) => !c.Cut ? c
        : Strings("SELECT text FROM clips WHERE id = ? AND hash = ?", c.Id, c.Hash).FirstOrDefault() is { } text ? c with { Text = text, Cut = false } : null;

    bool? utf16;
    bool Utf16 => utf16 ??= Strings("PRAGMA encoding").FirstOrDefault() == "UTF-16le";

    /// Changes whenever anything in the database does, whichever connection did it.
    public (long, int) Edition => (DataVersion(), sqlite3_total_changes(h));

    /// Everything about an item but its text and file, so the clips_list index answers alone.
    static (string Sql, object?[] Args) Filter(ClipKind? kind, string? source, double from, double to)
    {
        var sql = "WHERE created >= ? AND created <= ?";
        var args = new List<object?> { from, to };
        // Image files (like screenshots) count as images too; Search looks at their names.
        if (kind == ClipKind.Image) sql += " AND kind IN ('image', 'file')";
        else if (kind is { } k) { sql += " AND kind = ?"; args.Add(k.Name()); }
        // A linked device's name finds everything synced from it.
        if (source != null) { sql += " AND (source = ? COLLATE NOCASE OR origin IN (SELECT id FROM devices WHERE name = ? COLLATE NOCASE))"; args.Add(source); args.Add(source); }
        return (sql + Prefs.HiddenSql, args.ToArray());
    }

    public long Count(ClipKind? kind, string? source, double from, double to)
    {
        var (where, args) = Filter(kind, source, from, to);
        return Scalar("SELECT count(*) FROM clips " + where, args);
    }

    /// Items matching the filters, newest first. `texts` reads their texts. Only a picture has a file, which is looked up in
    /// a subquery so that everything else still comes from the index.
    public Reading Rows(ClipKind? kind, string? source, double from, double to, Texts texts)
    {
        var (where, args) = Filter(kind, source, from, to);
        return new Reading(this, texts, "SELECT id,created,kind,source,hash,origin,remote,CASE kind WHEN 'image' THEN (SELECT t.file FROM clips t WHERE t.id = clips.id) END " +
            $"FROM clips {where} ORDER BY created DESC, id DESC", args);
    }

    public sealed class Reading : IDisposable
    {
        readonly Db db;
        readonly Texts texts;
        readonly string sql;
        readonly IntPtr s;
        char[] source = new char[64];

        public Reading(Db db, Texts texts, string sql, object?[] args) { this.db = db; this.texts = texts; this.sql = sql; s = db.Prepare(sql, args); }

        public bool Next()
        {
            var rc = sqlite3_step(s);
            db.Check(rc);
            return rc == SQLITE_ROW;
        }

        public long Id => sqlite3_column_int64(s, 0);
        public double Time => sqlite3_column_double(s, 1);
        public ClipKind? Kind => Store.ParseKind(Column(s, 2));
        public string Hash => Column(s, 4);

        public bool SourceMatches(string query)
        {
            var (p, count) = (sqlite3_column_text16(s, 3), sqlite3_column_bytes16(s, 3) / 2);
            if (count < query.Length) return false;
            if (source.Length < count) source = new char[count];
            Marshal.Copy(p, source, 0, count);
            return Search.Matches(source, count, query);
        }

        /// Gets this item's text ready in `texts`. False when it was deleted a moment ago.
        public bool Open() => texts.Open(Id);

        /// Only long text is cut: a list of files is needed whole. `cut` leaves the text out altogether.
        public Clip Clip(ClipKind kind, bool cut)
        {
            var most = cut ? 0 : kind == ClipKind.Text ? Start : int.MaxValue;
            var text = !cut && Open() ? texts.Head(most) : "";
            return new(Id, kind, text, sqlite3_column_type(s, 7) == SQLITE_NULL ? null : Column(s, 7), Column(s, 3), Local(Time))
                { Time = Time, Hash = Hash, Origin = Column(s, 5), Remote = sqlite3_column_int64(s, 6) != 0, Cut = cut || texts.Length > most };
        }

        public void Dispose() => db.Done(sql, s);
    }

    /// Reads a text a piece at a time, right where SQLite has it, instead of having a copy made of all of it.
    public sealed class Texts : IDisposable
    {
        readonly Db db;
        IntPtr blob;
        long open = -1;
        string? whole;   // for a database whose texts aren't UTF-16, which SQLite has to convert
        char[] piece = new char[8192];
        public int Length { get; private set; }
        /// Longer than what's as quick to look through as to look up.
        public bool Long => Length > 4096;

        public Texts(Db db) => this.db = db;

        /// False when the item is gone.
        public bool Open(long id)
        {
            if (open == id) return true;
            (open, whole) = (-1, null);
            if (db.Utf16)
            {
                var rc = blob == IntPtr.Zero ? sqlite3_blob_open(db.h, "main", "clips", "text", id, 0, out blob) : sqlite3_blob_reopen(blob, id);
                if (rc == 0) { (open, Length) = (id, sqlite3_blob_bytes(blob) / 2); return true; }
                Dispose();   // one that failed can't be opened again
            }
            whole = db.Strings("SELECT text FROM clips WHERE id = ?", id).FirstOrDefault();
            if (whole == null) return false;
            (open, Length) = (id, whole.Length);
            return true;
        }

        /// Gets part of it into the start of `piece`.
        void Read(int from, int count)
        {
            if (count == 0) return;
            if (piece.Length < count) piece = new char[count];
            if (whole != null) whole.CopyTo(from, piece, 0, count);
            else if (sqlite3_blob_read(blob, piece, count * 2, from * 2) != 0) throw new InvalidOperationException("SQLite: couldn't read an item's text");
        }

        /// The first `n` characters, without cutting an emoji in half.
        public string Head(int n)
        {
            var count = Math.Min(n, Length);
            if (count == 0) return "";
            Read(0, count);
            return new string(piece, 0, count < Length && char.IsHighSurrogate(piece[count - 1]) ? count - 1 : count);
        }

        public string End(int n)
        {
            var count = Math.Min(n, Length);
            Read(Length - count, count);
            return new string(piece, 0, count);
        }

        /// `hash` is for a long text: that's made from the text itself, so what's known about it stays true.
        public bool Matches(string query, string? hash)
        {
            var known = hash != null ? Search.Letters.Of(hash) : null;
            if (known != null && !known.May(query)) return false;
            var letters = hash != null && known == null ? new Search.Letters(Length) : null;
            var again = query.Length - 1;   // each piece starts with the end of the one before, for a match across the two
            for (var at = 0; at < Length;)
            {
                var before = Math.Min(again, at);
                var count = Math.Min(Math.Max(32768, again * 2), Length - at + before);
                Read(at - before, count);
                if (Search.Matches(piece, count, query)) return true;
                letters?.Add(piece, before, count);
                at += count - before;
            }
            if (letters != null) letters.Keep(hash!);
            return false;
        }

        public void Dispose() { if (blob != IntPtr.Zero) sqlite3_blob_close(blob); blob = IntPtr.Zero; open = -1; }
    }

    [DllImport("winsqlite3.dll")] static extern int sqlite3_total_changes(IntPtr db);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_blob_open(IntPtr db, string schema, string table, string column, long row, int write, out IntPtr blob);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_blob_reopen(IntPtr blob, long row);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_blob_bytes(IntPtr blob);
    [DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)] static extern int sqlite3_blob_read(IntPtr blob, [Out] char[] into, int bytes, int from);
    [DllImport("winsqlite3.dll")] static extern int sqlite3_blob_close(IntPtr blob);
}
