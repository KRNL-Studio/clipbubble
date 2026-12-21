using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace ClipBubble;

// ClipBubble Pro, as on the Mac (Sources/Pro.swift) and Linux (clipbubble/pro.py): one purchase through Dodo Payments,
// unlocked on this PC with its license key. Free shows the last 24 hours and links one other device; Pro shows
// everything kept and links any number.

/// Store settings, all in one place.
static class ProConfig
{
    public const string Price = "$5";
    /// Dodo's public license endpoints. They need no API key, so none ships in the app.
    /// Test-mode keys work against https://test.dodopayments.com instead.
    public const string ApiBase = "https://live.dodopayments.com";
    public const string CheckoutUrl = "https://clipbubble.krnl.studio/#pricing";
    public const string ProductId = "pdt_0NuZLQFARjCtfJBiEoBBY";
    public const int TimeoutMs = 15000;
    public static readonly TimeSpan RevalidateEvery = TimeSpan.FromHours(24);
}

/// What this PC may do. Read from any thread: pairing asks from its own.
static class Tier
{
    public const int FreeHours = 24, FreeDevices = 1;
    static volatile bool pro;

    public static bool IsPro => pro;
    public static void Set(bool on) => pro = on;

    /// How far back lists reach: null is everything kept.
    public static double? SinceHours => pro ? null : FreeHours;

    /// Fine on Pro, for a device that's already linked (linking it again), or while under the free limit.
    public static bool CanLink(string device, ICollection<string> linked, bool isPro) =>
        isPro || linked.Contains(device) || linked.Count < FreeDevices;

    public static double HistoryHours(double? requested = null)
    {
        double max = SinceHours ?? 7 * 24;
        return requested is > 0 && requested.Value < max ? requested.Value : max;
    }

    public static bool MayLink(string device) => pro || CanLink(device, LinkedDevices.Current(), false);
    public static bool MayLinkAnother => pro || LinkedDevices.Current().Count < FreeDevices;

    public static string LimitMessage(string here) =>
        $"{here} already has a linked device. Manage its links in ClipBubble settings on that computer.";

#if DEBUG
    public const bool IsDevelopmentBuild = true;
#else
    public const bool IsDevelopmentBuild = false;
#endif

    /// `--pro yes|no` (or `-pro`) or CLIPBUBBLE_PRO=1|0, for trying both tiers. Forcing free works in any build;
    /// forcing Pro only in a Debug build, so a release can't be unlocked from the command line.
    public static bool? Override(string[] args, string? environment, bool development)
    {
        static bool? Parse(string? v) => v?.Trim().ToLowerInvariant() switch
        {
            "1" or "yes" or "true" or "pro" => true,
            "0" or "no" or "false" or "free" => false,
            _ => null,
        };
        var at = Array.FindIndex(args, a => a is "--pro" or "-pro");
        var forced = at >= 0 && at + 1 < args.Length ? Parse(args[at + 1]) : Parse(environment);
        return forced == true && !development ? null : forced;
    }
}

/// One name per linked device, however it was linked, so Direct Sync and SSH count the same.
static class LinkedDevices
{
    public static string Direct(string id) => DirectPeers.Prefix + id.ToLowerInvariant();
    public static string Ssh(string host) => "ssh:" + host;
    public static string Key(string key) => "key:" + key.Trim().Split(' ').Last();

    /// Direct Sync devices, hosts from ~/.ssh/config that are switched on, and phones or computers that linked here.
    public static HashSet<string> Collect(IEnumerable<string> direct, IEnumerable<string> hosts, IEnumerable<string> keys)
    {
        var all = new HashSet<string>(direct.Select(Direct));
        foreach (var h in hosts)
            if (!h.StartsWith(DirectPeers.Prefix, StringComparison.Ordinal)) all.Add(Ssh(h));
        foreach (var k in keys) all.Add(Key(k));
        return all;
    }

    /// The running Direct service's devices. The app sets it once sync starts.
    public static Func<IEnumerable<string>> DirectIds = () => Array.Empty<string>();

    public static HashSet<string> Current() =>
        Collect(DirectIds(), Engine.Hosts, LinkedPhones.All().Select(p => p.Key));
}

/// What's saved about Pro on this PC.
sealed class ProRecord
{
    public string? Key, Instance;
    public bool Valid;
    /// Unix seconds: the last answer from Dodo, and the last time it was asked.
    public double? Checked, Attempted;

    public bool Licensed => Key is { Length: > 0 } && Instance is { Length: > 0 } && Valid;

    /// Checked on launch, then once a day. An unanswered try waits an hour before the next.
    public bool Due(double now)
    {
        if (Key is not { Length: > 0 } || Instance is not { Length: > 0 }) return false;
        if (Attempted is { } tried && now - tried < 3600) return false;
        return Checked is not { } at || now - at >= ProConfig.RevalidateEvery.TotalSeconds;
    }

    public ProRecord Copy() => (ProRecord)MemberwiseClone();

    public string ToJson() => Store.Json.Serialize(new Dictionary<string, object?>
    {
        ["key"] = Key, ["instance"] = Instance, ["valid"] = Valid, ["checked"] = Checked, ["attempted"] = Attempted,
    });

    public static ProRecord Parse(string json)
    {
        var d = Store.Json.Deserialize<Dictionary<string, object?>>(json) ?? new Dictionary<string, object?>();
        string? Text(string k) => d.TryGetValue(k, out var v) ? v as string : null;
        double? Number(string k)
        {
            if (!d.TryGetValue(k, out var v) || v is not (int or long or decimal or double)) return null;
            return Convert.ToDouble(v, CultureInfo.InvariantCulture);
        }
        var valid = d.TryGetValue("valid", out var flag) && flag is true;
        return new ProRecord
        {
            Key = Text("key"), Instance = Text("instance"),
            Valid = valid, Checked = Number("checked"), Attempted = Number("attempted"),
        };
    }

    /// The state machine: what each answer from Dodo does to what's saved. Being offline never takes Pro away.
    public ProRecord Applying(LicenseReply reply, double at, string? key = null)
    {
        var r = Copy();
        switch (reply.Kind)
        {
            case LicenseAnswer.Activated:
                r.Key = key ?? r.Key;
                r.Instance = reply.Detail;
                r.Valid = true;
                r.Checked = r.Attempted = at;
                break;
            case LicenseAnswer.Valid:
                r.Valid = true;
                r.Checked = r.Attempted = at;
                break;
            case LicenseAnswer.Invalid:
                r.Valid = false;
                r.Checked = r.Attempted = at;
                break;
            case LicenseAnswer.Deactivated:
                r.Key = null;
                r.Instance = null;
                r.Valid = false;
                r.Checked = null;
                r.Attempted = null;
                break;
            case LicenseAnswer.Offline:
                r.Attempted = at;
                break;
        }
        return r;
    }
}

/// Where the license is kept.
interface IProVault
{
    ProRecord? Load();
    bool Save(ProRecord record);
}

sealed class MemoryVault : IProVault
{
    public ProRecord? Saved;
    public ProRecord? Load() => Saved?.Copy();
    public bool Save(ProRecord record) { Saved = record.Copy(); return true; }
}

enum LicenseAnswer { Activated, Valid, Invalid, Deactivated, Refused, Offline }

/// What Dodo said. Offline covers timeouts, server errors and anything else that isn't an answer about the key.
/// Detail is the activation's id for Activated, and what to tell the person for Refused.
sealed record LicenseReply(LicenseAnswer Kind, string? Detail = null);

/// Dodo Payments' license key endpoints.
static class LicenseApi
{
    /// (status, body), or null when nothing answered at all.
    public delegate (int Status, string Body)? Poster(string url, string json);

    public static (int Status, string Body)? HttpPost(string url, string json)
    {
        try
        {
#if NETFRAMEWORK
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
#else
#pragma warning disable SYSLIB0014 // Shared with the .NET Framework client. Portable tests inject a local transport.
#endif
            var request = (HttpWebRequest)WebRequest.Create(url);
#if !NETFRAMEWORK
#pragma warning restore SYSLIB0014
#endif
            request.Method = "POST";
            request.ContentType = "application/json";
            request.Accept = "application/json";
            request.UserAgent = "ClipBubble/" + Engine.Version;
            request.AllowAutoRedirect = false;
            request.Timeout = request.ReadWriteTimeout = ProConfig.TimeoutMs;
            var bytes = Encoding.UTF8.GetBytes(json);
            using (var body = request.GetRequestStream()) body.Write(bytes, 0, bytes.Length);
            using var response = (HttpWebResponse)request.GetResponse();
            return ((int)response.StatusCode, Read(response));
        }
        catch (WebException e) when (e.Response is HttpWebResponse response)
        {
            using (response) return ((int)response.StatusCode, Read(response));
        }
        catch (Exception e) when (e is WebException or IOException or InvalidOperationException or NotSupportedException or UriFormatException)
        {
            return null;
        }
    }

    static string Read(WebResponse response)
    {
        try
        {
            using var reader = new StreamReader(response.GetResponseStream()!, Encoding.UTF8);
            return reader.ReadToEnd();
        }
        catch (Exception e) when (e is IOException or WebException) { return ""; }
    }

    static (int? Status, Dictionary<string, object?>? Json) Send(Poster post, string baseUrl, string path, Dictionary<string, object?> body)
    {
        if (post(baseUrl.TrimEnd('/') + "/licenses/" + path, Store.Json.Serialize(body)) is not { } got) return (null, null);
        Dictionary<string, object?>? json = null;
        if (!string.IsNullOrWhiteSpace(got.Body))
        {
            try { json = Store.Json.Deserialize<Dictionary<string, object?>>(got.Body); }
            catch (Exception e) when (e is ArgumentException or InvalidOperationException or FormatException) { }
        }
        return (got.Status, json);
    }

    public static LicenseReply Activate(Poster post, string key, string name, string baseUrl = ProConfig.ApiBase)
    {
        var (status, json) = Send(post, baseUrl, "activate", new Dictionary<string, object?> { ["license_key"] = key, ["name"] = name });
        switch (status)
        {
            case 200 or 201:
                if (json == null || !json.TryGetValue("id", out var id) || id is not string { Length: > 0 } instance)
                    return new LicenseReply(LicenseAnswer.Offline);
                if (!json.TryGetValue("product", out var data) || data is not IDictionary<string, object> product ||
                    !product.TryGetValue("product_id", out var productId) || !Equals(productId, ProConfig.ProductId))
                {
                    Deactivate(post, key, instance, baseUrl);
                    return new LicenseReply(LicenseAnswer.Refused, "Use the license key from your ClipBubble Pro receipt.");
                }
                return new LicenseReply(LicenseAnswer.Activated, instance);
            case 403:
                return new LicenseReply(LicenseAnswer.Refused, "This license key isn't active. If you just bought it, wait a minute and try again.");
            case 404:
                return new LicenseReply(LicenseAnswer.Refused, "That license key wasn't found. Check it against the one in your receipt email.");
            case 422:
                return new LicenseReply(LicenseAnswer.Refused,
                    $"This key couldn't be activated. Check your ClipBubble Pro receipt and try again.");
            default:
                return new LicenseReply(LicenseAnswer.Offline);
        }
    }

    /// Only a clear answer about the key changes anything: valid, not valid, or no such key.
    public static LicenseReply Validate(Poster post, string key, string instance, string baseUrl = ProConfig.ApiBase)
    {
        var (status, json) = Send(post, baseUrl, "validate",
            new Dictionary<string, object?> { ["license_key"] = key, ["license_key_instance_id"] = instance });
        if (status == 200 && json != null && json.TryGetValue("valid", out var v) && v is bool valid)
            return new LicenseReply(valid ? LicenseAnswer.Valid : LicenseAnswer.Invalid);
        return new LicenseReply(status is 403 or 404 ? LicenseAnswer.Invalid : LicenseAnswer.Offline);
    }

    /// 403 and 404 mean this activation is already gone, which is what was wanted.
    public static LicenseReply Deactivate(Poster post, string key, string instance, string baseUrl = ProConfig.ApiBase)
    {
        var (status, _) = Send(post, baseUrl, "deactivate",
            new Dictionary<string, object?> { ["license_key"] = key, ["license_key_instance_id"] = instance });
        return new LicenseReply(status is >= 200 and < 300 or 403 or 404 ? LicenseAnswer.Deactivated : LicenseAnswer.Offline);
    }

    /// Keys pasted from an email often carry spaces, quotes or a line break.
    public static string Clean(string? typed) => (typed ?? "").Trim().Trim('"', '\'').Trim();
}

enum ProStatus { Free, Pro }

/// Pro for this PC: keeps the license checked and says when Pro changes.
/// Activate, Validate, Recheck and Deactivate talk to the network: call them off the UI thread.
sealed class ProStore
{
    public static ProStore? Shared { get; set; }

    readonly object gate = new();
    readonly IProVault vault;
    readonly LicenseApi.Poster post;
    readonly string baseUrl;
    readonly Func<double> now;
    readonly Func<string> computerName;
    readonly bool? forced;
    Timer? timer;

    public ProRecord Record { get; private set; }
    public bool IsPro { get; private set; }
    /// Raised on whichever thread changed Pro.
    public event Action? Changed;

    public ProStore(IProVault vault, LicenseApi.Poster? post = null, string baseUrl = ProConfig.ApiBase,
        Func<double>? now = null, Func<string>? computerName = null, bool? forced = null)
    {
        this.vault = vault;
        this.post = post ?? new LicenseApi.Poster(LicenseApi.HttpPost);
        this.baseUrl = baseUrl;
        this.now = now ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0);
        this.computerName = computerName ?? (() => Environment.GetEnvironmentVariable("CLIPBUBBLE_DEVICE_NAME") is { Length: > 0 } n ? n : Environment.MachineName);
        this.forced = forced;
        Record = vault.Load() ?? new ProRecord();
    }

    public ProStatus Status => IsPro ? ProStatus.Pro : ProStatus.Free;
    public string StatusText => IsPro ? "Pro" : "Free";

    public ProStore Bootstrap()
    {
        Publish();
        return this;
    }

    void Publish()
    {
        bool changed;
        lock (gate)
        {
            var on = forced ?? Record.Licensed;
            changed = on != IsPro;
            IsPro = on;
            Tier.Set(on);
        }
        if (changed) Changed?.Invoke();
    }

    bool Apply(LicenseReply reply, string? key = null, string? expectedInstance = null)
    {
        bool saved;
        lock (gate)
        {
            // A validation can finish after this computer has changed or removed its key.
            if (expectedInstance != null && Record.Instance != expectedInstance) return false;
            var next = Record.Applying(reply, now(), key);
            if (next.ToJson() == Record.ToJson()) return true;
            saved = vault.Save(next);
            if (!saved && reply.Kind == LicenseAnswer.Activated) return false;
            Record = next;
        }
        Publish();
        return saved;
    }

    /// Whether it worked, and what to tell the person.
    public (bool Ok, string Message) Activate(string? typed)
    {
        var key = LicenseApi.Clean(typed);
        if (key.Length == 0) return (false, "Paste the license key from your receipt email.");
        var reply = LicenseApi.Activate(post, key, computerName(), baseUrl);
        if (reply.Kind == LicenseAnswer.Activated && !Apply(reply, key))
        {
            LicenseApi.Deactivate(post, key, reply.Detail!, baseUrl);
            return (false, "Couldn't save your key. Check access to the ClipBubble data folder and try again.");
        }
        return reply.Kind switch
        {
            LicenseAnswer.Activated => (true, "Pro is on. Thank you for supporting ClipBubble!"),
            LicenseAnswer.Refused => (false, reply.Detail ?? "That key didn't work."),
            _ => (false, "Couldn't reach the license server. Check your connection and try again."),
        };
    }

    /// Asks Dodo about the saved key when it's due (or always, with force). Null when nothing was asked.
    public LicenseAnswer? Validate(bool force = false)
    {
        string key, instance;
        lock (gate)
        {
            if (Record.Key is not { Length: > 0 } k || Record.Instance is not { Length: > 0 } i) return null;
            if (!force && !Record.Due(now())) return null;
            (key, instance) = (k, i);
        }
        var reply = LicenseApi.Validate(post, key, instance, baseUrl);
        return Apply(reply, expectedInstance: instance) ? reply.Kind : null;
    }

    /// Restore / check again: asks Dodo about the saved key and says what it found.
    public string Recheck()
    {
        if (Record.Key is not { Length: > 0 }) return "Enter your license key, then choose Activate.";
        return Validate(force: true) switch
        {
            LicenseAnswer.Valid => "Your license is active on this computer.",
            LicenseAnswer.Invalid => "This license key is no longer active on this computer.",
            _ => "Couldn't reach the license server. Your access is unchanged. ClipBubble will check again later.",
        };
    }

    /// Removes this computer's activation without affecting the others.
    public (bool Ok, string Message) Deactivate()
    {
        if (Record.Key is not { Length: > 0 } key || Record.Instance is not { Length: > 0 } instance) return (true, "");
        var reply = LicenseApi.Deactivate(post, key, instance, baseUrl);
        if (!Apply(reply, expectedInstance: instance))
            return (false, "Couldn't update the saved key. Check the current license in Settings.");
        return reply.Kind == LicenseAnswer.Deactivated
            ? (true, "Deactivated on this computer. Your other devices are unchanged.")
            : (false, "Couldn't reach the license server, so the key is still active here. Try again in a moment.");
    }

    /// Checks the key now, then once a day, off the UI thread.
    public void Start()
    {
        if (timer != null) return;
        Task.Run(() => Validate());
        timer = new Timer(_ => Validate(), null, TimeSpan.FromHours(1), TimeSpan.FromHours(1));
    }
}
