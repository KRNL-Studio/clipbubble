using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace ClipBubble.Benchmarks;

/// The part of `--bench` that needs Windows: the panel, thumbnails and the real program starting and sitting idle.
static class BenchUI
{
    static readonly byte[][] pictures = Enumerable.Range(0, 8).Select(i => Picture(2560, 1440, i)).ToArray();
    public static byte[] Shot(int i) => pictures[i % pictures.Length];

    /// A desktop-like picture: windows with lines of text over a gradient, so it packs like a real screenshot.
    static byte[] Picture(int w, int h, int seed)
    {
        var r = new Random(seed);
        var v = new DrawingVisual();
        using (var dc = v.RenderOpen())
        {
            dc.DrawRectangle(new LinearGradientBrush(Color.FromRgb((byte)r.Next(256), 90, 160), Color.FromRgb(20, (byte)r.Next(256), 80), 40), null, new Rect(0, 0, w, h));
            for (var i = 0; i < 4; i++)
            {
                var box = new Rect(r.Next(w / 2), r.Next(h / 2), w / 2.2, h / 2.2);
                dc.DrawRectangle(i % 2 == 0 ? Brushes.White : Brushes.Black, null, box);
                for (var y = 0; y < 28; y++)
                    dc.DrawText(new FormattedText(History.Line(r, 14), System.Globalization.CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                        new Typeface("Consolas"), 15, i % 2 == 0 ? Brushes.Black : Brushes.LightGreen, 1.0), new Point(box.X + 8, box.Y + 6 + y * 21));
            }
        }
        var rtb = new RenderTargetBitmap(w, h, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(v);
        return ClipBubble.Store.Png(rtb);
    }

    /// Runs what's queued on the UI thread until it has nothing left to do, layout and drawing included.
    static void Settle() => Dispatcher.CurrentDispatcher.Invoke(() => { }, DispatcherPriority.ContextIdle);

    /// How long the UI thread is stuck at most, and how long until what was asked for shows, over many runs.
    static void Interact(string name, int n, Model model, Action<int> act, int runs, bool waitForList = true)
    {
        var (stuck, shown) = (new List<double>(), new List<double>());
        var listed = false;
        Action<Change> changed = what => listed |= what == Change.Clips;
        model.Changed += changed;
        double longest = 0;
        long began = 0;
        double Since(long t) => (Stopwatch.GetTimestamp() - t) * 1000.0 / Stopwatch.Frequency;
        DispatcherHookEventHandler started = (_, _) => began = Stopwatch.GetTimestamp(), ended = (_, _) => { if (began != 0) longest = Math.Max(longest, Since(began)); began = 0; };
        var hooks = Dispatcher.CurrentDispatcher.Hooks;
        hooks.OperationStarted += started;
        hooks.OperationCompleted += ended;
        for (var i = -2; i < runs; i++)   // two to warm up
        {
            Settle();
            (longest, listed, began) = (0, false, 0);
            var t = Stopwatch.GetTimestamp();
            act(i + 2);
            longest = Math.Max(longest, Since(t));
            while (waitForList && !listed) { var frame = new DispatcherFrame(); Dispatcher.CurrentDispatcher.BeginInvoke(DispatcherPriority.Background, new Action(() => frame.Continue = false)); Dispatcher.PushFrame(frame); Thread.Yield(); }
            Settle();
            if (i < 0) continue;
            shown.Add(Since(t));
            stuck.Add(longest);
        }
        hooks.OperationStarted -= started;
        hooks.OperationCompleted -= ended;
        model.Changed -= changed;
        Bench.Report(name + ": longest freeze", n, stuck);
        Bench.Report(name + ": until it shows", n, shown);
    }

    static IEnumerable<DependencyObject> Visuals(DependencyObject root) =>
        Enumerable.Range(0, VisualTreeHelper.GetChildrenCount(root)).Select(i => VisualTreeHelper.GetChild(root, i)).SelectMany(c => new[] { c }.Concat(Visuals(c)));

    public static void Run(int n)
    {
        Tier.Set(true);
        Panel(n);
        Tier.Set(false);   // free also counts what it hides
        Panel(n, " (free)");
        Tier.Set(true);
        Startup(n);
    }

    static void Panel(int n, string tier = "")
    {
        var model = new Model();
        model.Refresh();
        var view = new PanelView(model, () => throw new InvalidOperationException());
        var peek = new PeekView(model, () => "Ctrl+Shift+Space");
        var window = new FloatingWindow(view.Width + 2 * Glass.Shadow, view.Height + 2 * Glass.Shadow, keyable: false) { Content = Glass.Wrap(view, 16) };
        void Open() { model.Reset(); window.Show(); model.Shown(); }

        var first = Stopwatch.StartNew();
        Open();
        Settle();
        if (tier == "") Bench.Report("panel: the first open", n, new() { first.Elapsed.TotalMilliseconds });
        Interact("panel: open" + tier, n, model, _ => Open(), 12, waitForList: false);
        if (tier == "") Bench.Note("panel: rows that exist, of the list", n, $"{Visuals(view).OfType<Row>().Count()} of {model.Clips.Count}");

        var word = History.Rare;
        Interact("panel: type a key of a rare word" + tier, n, model, i => model.Query = word.Substring(0, 1 + i % word.Length), 21);
        Interact("panel: type a key of a common word" + tier, n, model, i => model.Query = "there".Substring(0, 1 + i % 5), 20);
        Interact("panel: type a key that finds nothing" + tier, n, model, i => model.Query = "qqzz" + (char)('a' + i % 26), 12);
        if (tier != "") { window.Close(); return; }
        model.Query = "";
        Settle();
        Interact("panel: switch filter", n, model, _ => model.CycleFilter(1), 12);
        model.Filter = "all";
        Interact("panel: reload with nothing new", n, model, _ => model.Reload(), 12);
        using (var db = new Db())
            Interact("panel: a copy arrives while it's open", n, model, i => { db.Upsert(ClipKind.Text, $"arrived {n} {i}", null, "Notepad", $"t:arrived {n} {i}"); model.ReloadRecent(); model.Reload(); }, 12);
        Interact("panel: arrow down", n, model, _ => model.Move(1), 40, waitForList: false);
        var scroller = Visuals(Visuals(view).OfType<ListBox>().First()).OfType<ScrollViewer>().First();
        Interact("panel: scroll half a page", n, model, i => scroller.ScrollToVerticalOffset(i * 150), 40, waitForList: false);
        window.Hide();
        using (var db = new Db())
            Interact("peek: a copy arrives, its three rows drawn again", n, model, i => { db.Upsert(ClipKind.Text, $"closed {n} {i}", null, "Notepad", $"t:closed {n} {i}"); model.ReloadRecent(); }, 12, waitForList: false);
        window.Close();
        GC.KeepAlive(peek);
        if (n != Bench.Sizes[0]) return;

        var file = Path.Combine(Paths.Dir, "thumb.png");
        File.WriteAllBytes(file, Shot(0));
        Bench.Time("picture: a row's thumbnail of a 2560x1440 PNG", n, () => ClipBubble.Store.DecodeFit(file, 64));
        Bench.Time("picture: the preview of a 2560x1440 PNG", n, () => ClipBubble.Store.DecodeFit(file, 1400));
        var bitmap = Dib(2560, 1440);
        using (var db = new Db())
        {
            var recorder = new Recorder(db);
            var shot = 0;
            Bench.Time("copy: save a 2560x1440 bitmap", n, () =>
            {
                BitConverter.GetBytes(shot++).CopyTo(bitmap, 40);
                recorder.Record(new Snapshot(Array.Empty<string>(), null, null, bitmap), "Paint", DateTime.Now);
            }, runs: 7);
        }
    }

    static byte[] Dib(int w, int h)
    {
        var image = BitmapFrame.Create(new MemoryStream(Shot(1)));
        var dib = new byte[40 + w * h * 4];
        new FormatConvertedBitmap(image, PixelFormats.Bgr32, null, 0).CopyPixels(new Int32Rect(0, 0, w, h), dib, w * 4, 40);
        BitConverter.GetBytes(40).CopyTo(dib, 0);
        BitConverter.GetBytes(w).CopyTo(dib, 4);
        BitConverter.GetBytes(h).CopyTo(dib, 8);
        BitConverter.GetBytes((short)1).CopyTo(dib, 12);
        BitConverter.GetBytes((short)32).CopyTo(dib, 14);
        return dib;
    }

    /// The real ClipBubble.exe on this history: how soon the bubble is up, and what it does when nobody touches it.
    static void Startup(int n)
    {
        var exe = Path.Combine(AppContext.BaseDirectory, "ClipBubble.exe");
        var (up, first) = (new List<double>(), new List<double>());
        for (var i = 0; i < 4; i++)
        {
            var clock = Stopwatch.StartNew();
            using var p = Process.Start(new ProcessStartInfo(exe) { UseShellExecute = false })!;
            while (!Visible(p.Id) && clock.Elapsed.TotalSeconds < 30) Thread.Sleep(2);
            if (i > 0) up.Add(clock.Elapsed.TotalMilliseconds);   // the first start reads the program from disk
            if (i is 1 or 2) { Thread.Sleep(7_000); first.Add(Open(p.Id)); }
            if (i == 3)
            {
                Thread.Sleep(12_000);   // the folder import repeats after 8 s; then it's idle
                p.Refresh();
                Bench.Note("app: CPU used in its first 12 s", n, $"{p.TotalProcessorTime.TotalMilliseconds:0} ms");
                Bench.Note("app: private memory, never opened", n, $"{p.PrivateMemorySize64 / 1024.0 / 1024:0} MB");
                var cpu = p.TotalProcessorTime;
                var woken = Io.Woken(30, p.Id);
                p.Refresh();
                Bench.Note("app: idle for 30 s", n, $"{(p.TotalProcessorTime - cpu).TotalMilliseconds:0} ms of CPU, {woken / 30.0:0.0} wakeups a second");
                cpu = p.TotalProcessorTime;
                for (var copy = 0; copy < 10; copy++) { Clipboard.SetDataObject($"copied for the benchmark {n} {copy}", true); Thread.Sleep(2_000); }
                p.Refresh();
                Bench.Note("app: CPU used for a copy, panel closed", n, $"{(p.TotalProcessorTime - cpu).TotalMilliseconds / 10:0} ms");
                first.Add(Open(p.Id));
            }
            p.Kill();
            p.WaitForExit();
        }
        Bench.Report("app: start until the bubble shows", n, up);
        Bench.Report("app: the first open, until it answers again", n, first);
        Bench.Note("app: each first open", n, string.Join(", ", first.Select(ms => $"{ms:0}")) + " ms");
    }

    /// Asks the running app for its panel, the way a second launch does, and waits until its UI thread is free again.
    static double Open(int pid)
    {
        var before = Windows(pid);
        using var open = EventWaitHandle.OpenExisting(Program.OpenEvent);
        var clock = Stopwatch.StartNew();
        open.Set();
        IntPtr panel;
        while ((panel = Windows(pid).Except(before).FirstOrDefault()) == IntPtr.Zero && clock.Elapsed.TotalSeconds < 10) Thread.Sleep(1);
        var done = clock.Elapsed.TotalMilliseconds;
        for (var until = done + 500; clock.Elapsed.TotalMilliseconds < until; Thread.Sleep(1))
        {
            var asked = clock.Elapsed.TotalMilliseconds;
            SendMessageTimeout(panel, 0, IntPtr.Zero, IntPtr.Zero, 0, 5000, out _);
            if (clock.Elapsed.TotalMilliseconds - asked > 8) done = clock.Elapsed.TotalMilliseconds;
        }
        return done;
    }

    static bool Visible(int pid) => Windows(pid).Count > 0;

    static List<IntPtr> Windows(int pid)
    {
        var found = new List<IntPtr>();
        EnumWindows((h, _) =>
        {
            GetWindowThreadProcessId(h, out var owner);
            if (owner == pid && IsWindowVisible(h)) found.Add(h);
            return true;
        }, IntPtr.Zero);
        return found;
    }

    delegate bool WindowProc(IntPtr h, IntPtr arg);
    [DllImport("user32.dll")] static extern bool EnumWindows(WindowProc proc, IntPtr arg);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, int msg, IntPtr w, IntPtr l, int flags, int timeout, out IntPtr result);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out int pid);
}
