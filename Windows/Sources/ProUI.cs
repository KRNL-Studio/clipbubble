using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace ClipBubble;

// ClipBubble Pro's screens: the upgrade page, the row that stands in for hidden history, and the Settings section.

static class ProBrand
{
    public static readonly string
        Lock = UI.Glyph(0xE72E), Star = UI.Glyph(0xE735), History = UI.Glyph(0xE81C), Devices = UI.Glyph(0xE772),
        Tag = UI.Glyph(0xE8EC), Key = UI.Glyph(0xE8D7);

    public static Border Badge(double size = 10) => new()
    {
        Background = UI.Wash, CornerRadius = new CornerRadius(5), Padding = new Thickness(size * 0.6, 1, size * 0.6, 2),
        VerticalAlignment = VerticalAlignment.Center,
        Child = UI.Label("PRO", size, UI.Ink, FontWeights.Bold),
    };

    public static Border Button(string title, Action act, double height = 34)
    {
        var label = UI.Label(title, 13, UI.Ink, FontWeights.SemiBold);
        label.HorizontalAlignment = HorizontalAlignment.Center;
        label.VerticalAlignment = VerticalAlignment.Center;
        var b = new Border { Height = height, CornerRadius = new CornerRadius(7), Background = UI.Paper, Child = label, Cursor = Cursors.Hand };
        b.MouseEnter += (_, _) => b.Opacity = 0.88;
        b.MouseLeave += (_, _) => b.Opacity = 1;
        b.MouseLeftButtonUp += (_, _) => act();
        return b;
    }

    public static void OpenCheckout()
    {
        try { Process.Start(new ProcessStartInfo(ProConfig.CheckoutUrl) { UseShellExecute = true }); } catch (Win32Exception) { }
    }

    public static string Mask(string key) => key.Length <= 4 ? "••••" : "••••" + key.Substring(key.Length - 4);
}

/// A license key box with its Activate button. Reports what it typed and when to activate.
sealed class LicenseKeyEntry : Grid
{
    public readonly PasswordBox Box;

    public LicenseKeyEntry(string text, Action<string> typed, Action activate)
    {
        ColumnDefinitions.Add(new ColumnDefinition());
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Box = new PasswordBox
        {
            Password = text, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 11.5, Foreground = UI.Primary, CaretBrush = UI.Primary,
            Background = Brushes.Transparent, BorderThickness = new Thickness(0), VerticalAlignment = VerticalAlignment.Center,
            SelectionBrush = UI.AccentBrush, FocusVisualStyle = null,
        };
        var hint = UI.Label("License key from your receipt", 11.5, UI.Tertiary);
        hint.IsHitTestVisible = false;
        hint.VerticalAlignment = VerticalAlignment.Center;
        hint.Margin = new Thickness(2, 0, 0, 0);
        hint.Visibility = text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        Box.PasswordChanged += (_, _) => { typed(Box.Password); hint.Visibility = Box.Password.Length == 0 ? Visibility.Visible : Visibility.Collapsed; };
        Box.KeyDown += (_, e) => { if (e.Key == Key.Enter) { e.Handled = true; activate(); } };
        var field = new Grid();
        field.Children.Add(hint);
        field.Children.Add(Box);
        var frame = new Border
        {
            Background = UI.White(0.08), BorderBrush = UI.White(0.12), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 4, 8, 5), Child = field, Margin = new Thickness(0, 0, 6, 0),
        };
        Children.Add(frame);
        var go = new Border
        {
            CornerRadius = new CornerRadius(6), Background = UI.White(0.14), Padding = new Thickness(10, 4, 10, 5), Cursor = Cursors.Arrow,
            Child = UI.Label("Activate", 11.5, UI.Primary, FontWeights.Medium), VerticalAlignment = VerticalAlignment.Center,
        };
        go.MouseEnter += (_, _) => go.Background = UI.White(0.2);
        go.MouseLeave += (_, _) => go.Background = UI.White(0.14);
        go.MouseLeftButtonUp += (_, _) => activate();
        SetColumn(go, 1);
        Children.Add(go);
    }
}

/// Stands in for history free doesn't show: "12 older items — Pro shows your whole week". Opens the upgrade page.
sealed class LockedRow : Border
{
    readonly Model model;
    readonly TextBlock title = UI.Label("", 12, UI.Primary, FontWeights.Medium);

    public LockedRow(Model model)
    {
        this.model = model;
        Margin = new Thickness(10, 6, 10, 8);
        Padding = new Thickness(10, 8, 10, 8);
        CornerRadius = new CornerRadius(10);
        Background = UI.White(0.06);
        BorderBrush = UI.White(0.08);
        BorderThickness = new Thickness(1);
        Cursor = Cursors.Hand;
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition());
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = new Grid { Width = 28, Height = 28, Margin = new Thickness(0, 0, 10, 0), VerticalAlignment = VerticalAlignment.Center };
        tile.Children.Add(new Ellipse { Fill = UI.Paper });
        var lockIcon = UI.Icon(ProBrand.Lock, 12, UI.Ink);
        lockIcon.HorizontalAlignment = HorizontalAlignment.Center;
        tile.Children.Add(lockIcon);
        g.Children.Add(tile);
        var texts = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        texts.Children.Add(title);
        texts.Children.Add(UI.Label("Free shows the last 24 hours. Nothing older is deleted.", 10.5, UI.Secondary));
        Grid.SetColumn(texts, 1);
        g.Children.Add(texts);
        var unlock = new Border
        {
            Background = UI.Paper, CornerRadius = new CornerRadius(9), Padding = new Thickness(9, 2, 9, 3), Margin = new Thickness(8, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center, Child = UI.Label("Unlock", 11, UI.Ink, FontWeights.SemiBold),
        };
        Grid.SetColumn(unlock, 2);
        g.Children.Add(unlock);
        Child = g;
        MouseEnter += (_, _) => Background = UI.White(0.1);
        MouseLeave += (_, _) => Background = UI.White(0.06);
        MouseLeftButtonUp += (_, _) => model.Upgrade = "history";
        Update();
    }

    public static string Title(int count) => (count == 1 ? "1 older item" : $"{count} older items") + " — Pro shows your whole week";

    public void Update()
    {
        title.Text = Title(model.Locked);
        Visibility = model.Locked > 0 ? Visibility.Visible : Visibility.Collapsed;
    }
}

/// The upgrade page, over the panel: what Pro adds, the price, and where to put a key you already have.
sealed class UpgradeView : Grid
{
    readonly Model model;
    readonly string reason;
    readonly StackPanel content = new() { Margin = new Thickness(18, 14, 18, 18) };
    string key = "";
    string? note;
    bool busy;

    public UpgradeView(Model model, string reason)
    {
        this.model = model;
        this.reason = reason;
        Background = Brushes.Transparent;
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(50) });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1) });
        RowDefinitions.Add(new RowDefinition());

        var header = new Grid { Margin = new Thickness(16, 0, 16, 0) };
        var back = new StackPanel { Orientation = Orientation.Horizontal, Background = Brushes.Transparent, HorizontalAlignment = HorizontalAlignment.Left };
        back.Children.Add(UI.Icon(UI.Back, 12, UI.Secondary));
        var title = UI.Label("ClipBubble Pro", 16, UI.Primary, FontWeights.SemiBold);
        title.Margin = new Thickness(6, 0, 0, 0);
        title.VerticalAlignment = VerticalAlignment.Center;
        back.Children.Add(title);
        back.MouseLeftButtonUp += (_, _) => model.Upgrade = null;
        header.Children.Add(back);
        var esc = UI.Label("esc", 10, UI.Tertiary, FontWeights.Medium);
        esc.HorizontalAlignment = HorizontalAlignment.Right;
        esc.VerticalAlignment = VerticalAlignment.Center;
        header.Children.Add(esc);
        Children.Add(header);
        var divider = UI.Divider();
        SetRow(divider, 1);
        Children.Add(divider);
        var scroll = new ScrollViewer { Content = content, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, Focusable = false };
        SetRow(scroll, 2);
        Children.Add(scroll);

        Focusable = true;
        FocusVisualStyle = null;
        Render();
        Action changed = () => Dispatcher.BeginInvoke(new Action(Render));
        Loaded += (_, _) => { if (ProStore.Shared is { } p) p.Changed += changed; Keyboard.Focus(this); };
        Unloaded += (_, _) => { if (ProStore.Shared is { } p) p.Changed -= changed; };
    }

    public static (string Headline, string Detail) Pitch(string reason) => reason switch
    {
        "history" => ("See your whole week", "Free shows the last 24 hours. Pro shows everything ClipBubble keeps."),
        "devices" => ("Link all your devices", "Free links one other device. Pro links every phone and computer you have."),
        _ => ("Get more from ClipBubble", "Your whole week of history and every device, for one small price."),
    };

    void Render()
    {
        content.Children.Clear();
        var pro = ProStore.Shared;
        var isPro = pro?.IsPro == true;

        var hero = new Border { CornerRadius = new CornerRadius(11), Background = UI.Paper, Padding = new Thickness(14) };
        var heroRow = new Grid();
        heroRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        heroRow.ColumnDefinitions.Add(new ColumnDefinition());
        var tile = new Border { Width = 44, Height = 44, Background = UI.Ink, CornerRadius = new CornerRadius(10),
            Margin = new Thickness(0, 0, 12, 0), Child = ClipMark.Design(30), Padding = new Thickness(7) };
        heroRow.Children.Add(tile);
        var words = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var name = new StackPanel { Orientation = Orientation.Horizontal };
        name.Children.Add(UI.Label("ClipBubble", 20, UI.Ink, FontWeights.Bold));
        var badge = ProBrand.Badge(10);
        badge.Margin = new Thickness(7, 2, 0, 0);
        name.Children.Add(badge);
        words.Children.Add(name);
        var (headline, detail) = isPro ? ("You have Pro", "Your whole week of history, and every device linked. Thank you!") : Pitch(reason);
        var h = UI.Label(headline, 14, UI.Ink, FontWeights.SemiBold);
        h.Margin = new Thickness(0, 4, 0, 0);
        words.Children.Add(h);
        var d = UI.Label(detail, 11.5, UI.Muted);
        d.TextWrapping = TextWrapping.Wrap;
        d.TextTrimming = TextTrimming.None;
        d.Margin = new Thickness(0, 2, 0, 0);
        words.Children.Add(d);
        Grid.SetColumn(words, 1);
        heroRow.Children.Add(words);
        hero.Child = heroRow;
        content.Children.Add(hero);

        var features = new StackPanel { Margin = new Thickness(2, 14, 2, 0) };
        features.Children.Add(Feature(ProBrand.History, "Your whole week of history",
            "Search and paste anything from the last seven days."));
        features.Children.Add(Feature(ProBrand.Devices, "Every device, linked",
            "Phones and computers, as many as you like, over Direct Sync or SSH."));
        features.Children.Add(Feature(ProBrand.Tag, $"{ProConfig.Price} once, yours to keep",
            "One key works on all your computers. The iPhone app is free."));
        content.Children.Add(features);

        if (reason == "devices" && !isPro)
        {
            var swap = Text("Want a different device instead? Unlink the one you have in Settings, then link the new one.", 11, UI.Secondary);
            swap.Margin = new Thickness(2, 10, 2, 0);
            content.Children.Add(swap);
        }

        if (isPro)
        {
            var done = ProBrand.Button("Done", () => model.Upgrade = null);
            done.Margin = new Thickness(0, 16, 0, 0);
            content.Children.Add(done);
            return;
        }

        var buy = ProBrand.Button($"Buy Pro · {ProConfig.Price} once", ProBrand.OpenCheckout, 38);
        buy.Margin = new Thickness(0, 16, 0, 0);
        content.Children.Add(buy);
        var once = Text("One-time purchase. Your license key arrives by email.", 10.5, UI.Tertiary);
        once.HorizontalAlignment = HorizontalAlignment.Center;
        once.TextAlignment = TextAlignment.Center;
        once.Margin = new Thickness(0, 6, 0, 0);
        content.Children.Add(once);

        var already = UI.Label("Already bought it?", 12, UI.Primary, FontWeights.Medium);
        already.Margin = new Thickness(2, 16, 0, 6);
        content.Children.Add(already);
        content.Children.Add(new LicenseKeyEntry(key, t => key = t, Activate));
        if (note != null)
        {
            var n = Text(note, 11, UI.Secondary);
            n.Margin = new Thickness(2, 6, 2, 0);
            content.Children.Add(n);
        }
    }

    static TextBlock Text(string text, double size, Brush color)
    {
        var t = UI.Label(text, size, color);
        t.TextWrapping = TextWrapping.Wrap;
        t.TextTrimming = TextTrimming.None;
        return t;
    }

    static FrameworkElement Feature(string glyph, string title, string detail)
    {
        var g = new Grid { Margin = new Thickness(0, 5, 0, 5) };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition());
        var circle = new Grid { Width = 30, Height = 30, Margin = new Thickness(0, 0, 12, 0), VerticalAlignment = VerticalAlignment.Top };
        circle.Children.Add(new Ellipse { Fill = UI.Wash });
        var icon = UI.Icon(glyph, 13, UI.Ink);
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        circle.Children.Add(icon);
        g.Children.Add(circle);
        var texts = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        texts.Children.Add(UI.Label(title, 13, UI.Primary, FontWeights.Medium));
        texts.Children.Add(Text(detail, 11, UI.Secondary));
        Grid.SetColumn(texts, 1);
        g.Children.Add(texts);
        return g;
    }

    void Activate()
    {
        if (busy || ProStore.Shared is not { } pro) return;
        var typed = key;
        busy = true;
        note = "Checking your key…";
        Render();
        Task.Run(() =>
        {
            (bool Ok, string Message) result;
            try { result = pro.Activate(typed); }
            catch (Exception e) { result = (false, "Something went wrong: " + e.Message); }
            Dispatcher.BeginInvoke(new Action(() =>
            {
                busy = false;
                note = result.Message;
                if (result.Ok) key = "";
                Render();
            }));
        });
    }
}

partial class SettingsView
{
    string proKey = "";
    string? proNote;
    bool proBusy;
    LicenseKeyEntry? proEntry;

    bool ProKeyFocused() => proEntry?.Box.IsKeyboardFocusWithin == true;

    /// Status, the way to buy, and the key: activate, check again, or move it to another computer.
    void RenderPro(bool refocus)
    {
        proEntry = null;
        if (ProStore.Shared is not { } pro) return;
        var section = Section("ClipBubble Pro");
        var status = pro.Status;
        var detail = status switch
        {
            ProStatus.Free => "The last 24 hours of history and one linked device.",
            _ => "Your whole week of history, and every device linked.",
        };
        FrameworkElement trailing = status == ProStatus.Free
            ? ProBrand.Button($"Buy Pro · {ProConfig.Price} once", ProBrand.OpenCheckout, 24)
            : ProBrand.Badge(9);
        if (trailing is Border b && status == ProStatus.Free) { b.Padding = new Thickness(12, 0, 12, 0); ((TextBlock)b.Child).FontSize = 11.5; }
        section.Children.Add(Row(ProBrand.Star, pro.StatusText, detail, trailing));
        if (status == ProStatus.Free)
        {
            var more = Link("See what Pro adds", () => model.Upgrade = "settings");
            more.Margin = new Thickness(30, 0, 0, 2);
            section.Children.Add(more);
        }

        var record = pro.Record;
        if (record.Key is { Length: > 0 } key && record.Instance is { Length: > 0 })
        {
            var state = record.Valid ? "Active on this computer" : "No longer active";
            section.Children.Add(Row(ProBrand.Key, "License key " + ProBrand.Mask(key), state,
                Button("Check again", null, () => ProWork(pro.Recheck))));
            var off = Link("Deactivate on this computer…", () => ConfirmDeactivate(pro));
            off.Margin = new Thickness(30, 0, 0, 0);
            section.Children.Add(off);
        }
        if (status == ProStatus.Free)
        {
            var label = UI.Label("Activate with the license key from your purchase email.", 11, UI.Secondary);
            label.TextWrapping = TextWrapping.Wrap;
            label.Margin = new Thickness(30, 6, 0, 4);
            section.Children.Add(label);
            proEntry = new LicenseKeyEntry(proKey, t => proKey = t, () =>
            {
                var typed = proKey;
                ProWork(() =>
                {
                    var (ok, message) = pro.Activate(typed);
                    if (ok) Dispatcher.BeginInvoke(new Action(() => proKey = ""));
                    return message;
                });
            }) { Margin = new Thickness(30, 0, 0, 0) };
            section.Children.Add(proEntry);
            if (refocus)
            {
                var box = proEntry.Box;
                box.Loaded += (_, _) => { box.Focus(); };
            }
        }
        if (proNote != null) section.Children.Add(Note(proNote, top: 4));
        section.Children.Add(Note($"One purchase, {ProConfig.Price}. Use one key on all your computers.", top: 4));
    }

    /// Network work off the UI thread, with what it says shown when it's done.
    void ProWork(Func<string> work)
    {
        if (proBusy) return;
        proBusy = true;
        proNote = "Checking with the license server…";
        Render();
        Task.Run(() =>
        {
            string message;
            try { message = work(); }
            catch (Exception e) { message = "Something went wrong: " + e.Message; }
            Dispatcher.BeginInvoke(new Action(() => { proBusy = false; proNote = message; Render(); }));
        });
    }

    void ConfirmDeactivate(ProStore pro)
    {
        if (!app.Modal(() => Alert.Show(app.PanelWindow, "Deactivate Pro on this computer?",
                "This PC goes back to Free. Your other devices will stay activated.", "Deactivate"))) return;
        ProWork(() => pro.Deactivate().Message);
    }

    /// Phones and computers that linked here over SSH, each with a way to unlink it.
    void RenderLinkedPhones(StackPanel sync)
    {
        foreach (var (phone, key) in LinkedPhones.All())
        {
            var unlink = Button("Unlink", null, () => Task.Run(() =>
            {
                string? error = null;
                try { Pairing.Unlink(key); }
                catch (PairingException e) { error = e.Message; }
                catch (Exception e) when (e is System.IO.IOException or UnauthorizedAccessException) { error = e.Message; }
                Dispatcher.BeginInvoke(new Action(() => { if (error != null) model.ShowError("Couldn't unlink " + phone, error); Render(); }));
            }));
            sync.Children.Add(Row(UI.Phone, phone, "Linked to this PC over SSH", unlink));
        }
        if (!Tier.IsPro && LinkedDevices.Current().Count >= Tier.FreeDevices)
        {
            var limit = Note("Free ClipBubble links one device. Unlink it to link a different one, or get Pro to link them all.", top: 4);
            sync.Children.Add(limit);
            var more = Link("Link them all with Pro", () => model.Upgrade = "devices");
            more.Margin = new Thickness(0, 2, 0, 0);
            sync.Children.Add(more);
        }
    }
}
