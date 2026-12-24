using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace ClipBubble;

sealed class PairingException(string message) : Exception(message);

/// authorized_keys holds keys that aren't ClipBubble's. Every line it doesn't own stays byte for byte, because decoding
/// the file as text would rewrite any line that isn't valid UTF-8.
static class AuthorizedKeys
{
    public static void Add(string file, string line, string keyBody)
    {
        var lines = Lines(file).Where(l => !Has(l, keyBody)).ToList();
        while (lines.Count > 0 && lines[lines.Count - 1].Length == 0) lines.RemoveAt(lines.Count - 1);
        lines.Add(Encoding.UTF8.GetBytes(line));
        Write(file, lines);
    }

    /// Takes out the lines with this key. False when the file doesn't have it.
    public static bool Remove(string file, string keyBody)
    {
        var lines = Lines(file);
        var kept = lines.Where(l => !Has(l, keyBody)).ToList();
        if (kept.Count == lines.Count) return false;
        while (kept.Count > 0 && kept[kept.Count - 1].Length == 0) kept.RemoveAt(kept.Count - 1);
        Write(file, kept);
        return true;
    }

    static List<byte[]> Lines(string file)
    {
        var lines = new List<byte[]>();
        if (!File.Exists(file)) return lines;
        var data = File.ReadAllBytes(file);
        var start = 0;
        for (var i = 0; i <= data.Length; i++)
        {
            if (i < data.Length && data[i] != 10) continue;
            lines.Add(data.Skip(start).Take(i - start).ToArray());
            start = i + 1;
        }
        return lines;
    }

    static bool Has(byte[] line, string text) => Encoding.ASCII.GetString(line).Contains(text);

    /// To a temp file first, so a full disk fails before the keys are touched. Replace keeps the file's ACL, which sshd checks.
    static void Write(string file, List<byte[]> lines)
    {
        var tmp = file + ".clipbubble";
        File.WriteAllBytes(tmp, lines.SelectMany(l => l.Append((byte)10)).ToArray());
        if (File.Exists(file)) File.Replace(tmp, file, null);
        else File.Move(tmp, file);
    }
}

/// Phones and computers that linked to this PC over SSH, remembered so they can be listed, counted and unlinked:
/// an administrator's keys are in a file only an elevated process can read.
static class LinkedPhones
{
    const string Pref = "sync.phones";

    /// Each one's name and key body (the base64 after "ssh-ed25519").
    public static (string Name, string Key)[] All() =>
        (Prefs.Get<object?>(Pref, null) is System.Collections.IEnumerable e and not string ? e.OfType<string>() : Enumerable.Empty<string>())
        .Select(line => line.Split(new[] { ' ' }, 2))
        .Where(p => p[0].Length > 0)
        .Select(p => (p.Length > 1 ? p[1] : "Linked device", p[0]))
        .ToArray();

    public static void Add(string keyBody, string name) =>
        Save(All().Where(p => p.Key != keyBody).Append((name, keyBody)));

    public static void Remove(string keyBody) => Save(All().Where(p => p.Key != keyBody));

    static void Save(IEnumerable<(string Name, string Key)> phones) =>
        Prefs.Set(Pref, phones.Select(p => p.Key + " " + p.Name).ToArray());
}

/// Links an iPhone without a terminal, as the Mac (Sources/Pairing.swift) and Linux do. The QR code carries this PC's
/// addresses and a one-time code. The phone sends its SSH key back over the local network, and the key goes where
/// OpenSSH Server reads it, allowed to run only ClipBubble's relay.
sealed class Pairing
{
    /// A fixed port, so one firewall rule covers pairing. Any free port does if another app has it.
    public const int FixedPort = 47821;
    const string FirewallRule = "ClipBubble iPhone pairing";

    readonly string code;
    /// What a person types on another computer. Short, so a few wrong guesses end the listener.
    public readonly string ShortCode;
    const string Alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
    const int MaxWrong = 5;
    int wrong;
    readonly string name;
    readonly TcpListener listener;
    readonly Action<string> done;
    readonly Timer expiry;
    int stopped;
    /// Who was turned away because free links one device, if anyone.
    string? limited;

    /// Asked with the key before a phone or computer this PC hasn't linked is added. ClipBubble Pro sets it (Pro.cs).
    public static Func<string, bool> MayLink = _ => true;
    /// Told, on a background thread, when a device was turned away by MayLink.
    public Action? OnLimit;

    /// `done` gets what to show once it's over (linked, expired or failed), on a background thread.
    public Pairing(string name, Action<string> done)
    {
        var bytes = new byte[16];
        using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(bytes);
        code = string.Concat(bytes.Select(b => b.ToString("x2")));
        var shortBytes = new byte[8];
        using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(shortBytes);
        ShortCode = new string(shortBytes.Select(b => Alphabet[b % Alphabet.Length]).ToArray());
        this.name = name;
        this.done = done;
        try { listener = new TcpListener(IPAddress.Any, FixedPort); listener.Start(); }
        catch (SocketException) { listener = new TcpListener(IPAddress.Any, 0); listener.Start(); }
        new Thread(Serve) { IsBackground = true, Name = "ClipBubble pairing" }.Start();
        expiry = new Timer(_ => Finish("That code expired. Click Link iPhone… for a new one."), null, TimeSpan.FromMinutes(10), Timeout.InfiniteTimeSpan);
    }

    public string Link
    {
        get
        {
            var port = ((IPEndPoint)listener.LocalEndpoint).Port;
            return $"clipbubble://pair?u={Uri.EscapeDataString(Environment.UserName)}&h={string.Join(",", Addresses())}" +
                   $"&p={port}&c={code}&n={Uri.EscapeDataString(name)}";
        }
    }

    /// What to type into another computer's Add a computer: this PC's name, with the port if it's unusual.
    public string TypedAddress
    {
        get
        {
            var port = ((IPEndPoint)listener.LocalEndpoint).Port;
            var a = Addresses().FirstOrDefault() ?? Environment.MachineName;
            return port == FixedPort ? a : $"{a}:{port}";
        }
    }

    /// "K7QM-4ZTD", for showing.
    public string ShortCodeShown => ShortCode.Substring(0, 4) + "-" + ShortCode.Substring(4);

    /// Stops listening. True for the call that actually stopped it.
    public bool Stop()
    {
        if (Interlocked.Exchange(ref stopped, 1) == 1) return false;
        expiry.Dispose();
        listener.Stop();
        return true;
    }

    void Finish(string note)
    {
        if (Stop()) done(note);
    }

    void Serve()
    {
        while (true)
        {
            TcpClient c;
            try { c = listener.AcceptTcpClient(); }
            catch (Exception e) when (e is SocketException or ObjectDisposedException or InvalidOperationException) { return; }
            using (c)
            {
                var phone = Answer(c);
                if (phone != null) { Finish($"Linked {phone}. It syncs whenever ClipBubble is open there."); return; }
                if (limited != null)
                {
                    Finish($"{limited} wanted to link, but free ClipBubble links one device. Unlink the one you have, or get ClipBubble Pro to link them all.");
                    OnLimit?.Invoke();
                    return;
                }
                if (wrong >= MaxWrong) { Finish("Too many wrong codes, so linking stopped. Click Link iPhone… for a new code."); return; }
            }
        }
    }

    /// One request line of JSON in, one line out. The phone's name when it worked.
    string? Answer(TcpClient c)
    {
        var stream = c.GetStream();
        c.ReceiveTimeout = 10000;
        var buf = new List<byte>();
        try
        {
            var chunk = new byte[4096];
            while (!buf.Contains((byte)'\n') && buf.Count <= 8192)
            {
                var n = stream.Read(chunk, 0, chunk.Length);
                if (n == 0) return null;
                buf.AddRange(chunk.Take(n));
            }
        }
        catch (IOException) { return null; }
        var line = Encoding.UTF8.GetString(buf.TakeWhile(b => b != '\n').ToArray());
        var reply = new Dictionary<string, object> { ["ok"] = false };
        string? phone = null;
        try
        {
            var req = Store.Json.Deserialize<Dictionary<string, object>>(line);
            if (req != null && req.TryGetValue("code", out var got) && got is string given && SameCode(given)
                && req.TryGetValue("key", out var k) && k is string key && req.TryGetValue("name", out var nm) && nm is string phoneName)
            {
                if (!MayLink(key))
                {
                    limited = phoneName;
                    throw new PairingException($"{name} already has a linked device. Manage its links in ClipBubble settings on that computer.");
                }
                Authorize(key, phoneName);
                try { LinkedPhones.Add(key.Split(' ').Last(), phoneName); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
                reply = new Dictionary<string, object> { ["ok"] = true, ["user"] = Environment.UserName, ["name"] = name, ["hostKey"] = HostKey() ?? "" };
                phone = phoneName;
            }
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException) { }
        catch (PairingException e) { reply["error"] = e.Message; }
        if (phone == null && !reply.ContainsKey("error"))
        {
            wrong++;
            reply["error"] = wrong >= MaxWrong ? "Too many wrong codes, so this PC stopped linking. Start linking there again for a new code."
                : "That code isn't right. Check it on this PC and try again.";
        }
        try
        {
            var out_ = Encoding.UTF8.GetBytes(Store.Json.Serialize(reply) + "\n");
            stream.Write(out_, 0, out_.Length);
        }
        catch (IOException) { }
        return phone;
    }

    /// The QR code's long code, or the short one typed on a computer, where case, spaces and dashes don't matter.
    bool SameCode(string given) =>
        Same(given, code) || Same(new string(given.ToUpperInvariant().Where(char.IsLetterOrDigit).ToArray()), ShortCode);

    static bool Same(string given, string want)
    {
        if (given.Length != want.Length) return false;
        var diff = 0;
        for (var i = 0; i < want.Length; i++) diff |= given[i] ^ want[i];
        return diff == 0;
    }

    /// Adds the phone's key, limited to running this app's relay: no shell, no forwarding, no terminal. An
    /// administrator's keys live in one file shared by all administrators, which only an elevated process can write,
    /// so Windows asks first.
    public static void Authorize(string key, string phone)
    {
        var parts = key.Split(' ');
        if (parts.Length != 2 || parts[0] != "ssh-ed25519" || parts[1].Length == 0 || !parts[1].All(ch => ch < 128 && (char.IsLetterOrDigit(ch) || "+/=".IndexOf(ch) >= 0)))
            throw new PairingException("That isn't an iPhone key ClipBubble made.");
        var exe = Process.GetCurrentProcess().MainModule!.FileName;
        var label = new string(phone.Where(ch => ch < 128 && (char.IsLetterOrDigit(ch) || ch is ' ' or '-')).Take(40).ToArray());
        var line = $"restrict,command=\"\\\"{exe}\\\" --peer\" {key} ClipBubble on {label}";
        if (UsesAdministratorsKeys()) WriteElevated(line, parts[1]);
        else WriteUserKeys(line, parts[1]);
    }

    /// Takes a linked phone or computer's key back out, so it can't connect any more.
    public static void Unlink(string keyBody)
    {
        var file = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh", "authorized_keys");
        try
        {
            if (!AuthorizedKeys.Remove(file, keyBody) && UsesAdministratorsKeys()) RemoveElevated(keyBody);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new PairingException("Couldn't take the key out of " + file + ".");
        }
        LinkedPhones.Remove(keyBody);
    }

    static void RemoveElevated(string keyBody)
    {
        static string Quote(string s) => "'" + s.Replace("'", "''") + "'";
        var script = $@"$ErrorActionPreference = 'Stop'
$f = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
if (-not (Test-Path $f)) {{ exit 0 }}
$lines = @(Get-Content $f | Where-Object {{ $_ -and -not $_.Contains({Quote(keyBody)}) }})
[IO.File]::WriteAllText($f, $(if ($lines.Count) {{ ($lines -join ""`n"") + ""`n"" }} else {{ '' }}))";
        if (RunElevated(script) != 0) throw new PairingException("Windows couldn't take the key out of the administrators' keys.");
    }

    static void WriteUserKeys(string line, string keyBody)
    {
        var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh");
        var file = Path.Combine(dir, "authorized_keys");
        try
        {
            Directory.CreateDirectory(dir);
            AuthorizedKeys.Add(file, line, keyBody);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new PairingException("Couldn't add the iPhone's key to " + file + ".");
        }
    }

    static void WriteElevated(string line, string keyBody)
    {
        static string Quote(string s) => "'" + s.Replace("'", "''") + "'";
        var script = $@"$ErrorActionPreference = 'Stop'
$f = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
$lines = @(if (Test-Path $f) {{ Get-Content $f | Where-Object {{ $_ -and -not $_.Contains({Quote(keyBody)}) }} }})
$lines += {Quote(line)}
[IO.File]::WriteAllText($f, (($lines -join ""`n"") + ""`n""))
icacls $f /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
if ($LASTEXITCODE -ne 0) {{ exit 1 }}";
        if (RunElevated(script) != 0) throw new PairingException("Windows couldn't add the iPhone's key for administrators.");
    }

    /// Runs PowerShell as administrator, after Windows asks the user. Its exit code.
    static int RunElevated(string script)
    {
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
        var info = new ProcessStartInfo("powershell.exe", "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded)
        {
            UseShellExecute = true, Verb = "runas", WindowStyle = ProcessWindowStyle.Hidden,
        };
        try
        {
            using var p = Process.Start(info)!;
            p.WaitForExit();
            return p.ExitCode;
        }
        catch (Win32Exception e) when (e.NativeErrorCode == 1223)
        {
            throw new PairingException("Windows needs your OK for that. Click Link iPhone… again and choose Yes.");
        }
    }

    /// OpenSSH for Windows reads an administrator's keys from one shared file, unless sshd_config was changed.
    static bool UsesAdministratorsKeys()
    {
        if (!IsAdministrator()) return false;
        var config = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "ssh", "sshd_config");
        try
        {
            return File.ReadAllLines(config).Any(l => l.TrimStart().StartsWith("Match Group administrators", StringComparison.OrdinalIgnoreCase));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return true; }
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int cls, out int info, int size, out int needed);

    static bool IsAdministrator()
    {
        using var id = WindowsIdentity.GetCurrent();
        if (new WindowsPrincipal(id).IsInRole(WindowsBuiltInRole.Administrator)) return true;
        // Under UAC an administrator runs with a filtered token that hides the group. Its elevation type gives it away.
        const int TokenElevationType = 18, Limited = 3;
        return GetTokenInformation(id.Token, TokenElevationType, out var type, sizeof(int), out _) && type == Limited;
    }

    /// The key sshd shows clients, so the phone checks it's talking to this PC from the first connection.
    static string? HostKey()
    {
        var file = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "ssh", "ssh_host_ed25519_key.pub");
        try { return string.Join(" ", File.ReadAllText(file).Split(new[] { ' ', '\n', '\r' }, StringSplitOptions.RemoveEmptyEntries).Take(2)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    /// The IPv4 address of every adapter a phone could reach: Wi-Fi and Ethernet first, never VMs, WSL or containers.
    internal static IEnumerable<string> Addresses()
    {
        var skip = new[] { "virtual", "hyper-v", "vethernet", "vmware", "virtualbox", "wsl", "docker", "bluetooth", "loopback" };
        return NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType != NetworkInterfaceType.Loopback)
            .Where(n => !skip.Any(w => (n.Name + " " + n.Description).IndexOf(w, StringComparison.OrdinalIgnoreCase) >= 0))
            .OrderBy(n => n.NetworkInterfaceType is NetworkInterfaceType.Wireless80211 or NetworkInterfaceType.Ethernet ? 0 : 1)
            .SelectMany(n => n.GetIPProperties().UnicastAddresses)
            .Where(a => a.Address.AddressFamily == AddressFamily.InterNetwork && !a.Address.ToString().StartsWith("169.254."))
            .Select(a => a.Address.ToString())
            .Distinct();
    }

    /// OpenSSH Server answers, and the firewall lets the phone reach pairing.
    public static bool Ready() => SshServerOn() && FirewallAllowsPairing();

    static bool SshServerOn()
    {
        try
        {
            using var c = new TcpClient();
            return c.ConnectAsync(IPAddress.Loopback, 22).Wait(500) && c.Connected;
        }
        catch (Exception e) when (e is SocketException or AggregateException) { return false; }
    }

    static bool FirewallAllowsPairing()
    {
        var info = new ProcessStartInfo("netsh", $"advfirewall firewall show rule name=\"{FirewallRule}\"")
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true,
        };
        try
        {
            using var p = Process.Start(info)!;
            var rule = p.StandardOutput.ReadToEnd();
            p.WaitForExit();
            // A rule from before Direct Sync opens only the pairing port.
            return p.ExitCode == 0 && rule.Contains(DirectServer.DefaultPort.ToString());
        }
        catch (Win32Exception) { return false; }
    }

    /// Turns on OpenSSH Server, which the phone's SSH connection reaches, and lets the phone through the firewall
    /// for it, for pairing and for Direct Sync. Windows asks first. Installing the server can take a few minutes.
    public static void SetUp()
    {
        var script = $@"$ErrorActionPreference = 'Stop'
$c = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*' | Select-Object -First 1
if ($c.State -ne 'Installed') {{ Add-WindowsCapability -Online -Name $c.Name | Out-Null }}
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {{
  New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow | Out-Null
}}
Remove-NetFirewallRule -DisplayName '{FirewallRule}' -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName '{FirewallRule}' -Direction Inbound -Protocol TCP -LocalPort {FixedPort},{DirectServer.DefaultPort} -Action Allow | Out-Null";
        if (RunElevated(script) != 0 || !SshServerOn())
            throw new PairingException("Couldn't turn on OpenSSH Server. Turn it on in Settings → System → Optional features, then try again.");
    }
}

sealed record DirectQr(string Id, string Fingerprint, string[] Addresses, int Port, string Code, string Name, string Os)
{
    public static DirectQr Parse(string link)
    {
        const string prefix = "clipbubble://direct?";
        const string invalid = "That is not a ClipBubble Direct pairing link.";
        if (link.Length > 4096 || !link.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) || link.Contains("#"))
            throw new PairingException(invalid);
        var fields = new Dictionary<string, string>();
        foreach (var part in link.Substring(prefix.Length).Split('&'))
        {
            var eq = part.IndexOf('=');
            if (eq <= 0 || fields.ContainsKey(part.Substring(0, eq))) throw new PairingException(invalid);
            fields.Add(part.Substring(0, eq), part.Substring(eq + 1));
        }
        string Get(string key) => fields.TryGetValue(key, out var value) ? Uri.UnescapeDataString(value) : "";
        var id = Get("id");
        var fp = Get("fp");
        var code = Get("c");
        var name = Get("n");
        var os = Get("os");
        var addresses = Get("h").Split(',').Distinct().ToArray();
        if (Get("v") != "2" || !DirectWire.DeviceId(id) || !DirectWire.Hex(fp, 64) || !DirectWire.Hex(code, 32)
            || addresses.Any(a => Uri.CheckHostName(a) == UriHostNameType.Unknown) || string.IsNullOrWhiteSpace(name)
            || !DirectWire.KnownOs(os) || !int.TryParse(Get("p"), System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out var port) || port is < 1 or > 65535)
            throw new PairingException(invalid);
        return new DirectQr(id, fp, addresses, port, code, name, os);
    }
}

static class DirectPairingClient
{
    public static Task<DirectPeer> Nearby(DirectIdentity identity, string name, DirectNearby nearby,
        Func<DirectPairRequest, CancellationToken, Task<bool>> approve, CancellationToken token = default) =>
        Pair(identity, name, nearby.Id, nearby.Name, nearby.Os, nearby.Addresses, nearby.Port, null, null, approve, token);

    public static Task<DirectPeer> Scan(DirectIdentity identity, string name, DirectQr qr, CancellationToken token = default) =>
        Pair(identity, name, qr.Id, qr.Name, qr.Os, qr.Addresses, qr.Port, qr.Fingerprint, qr.Code, null, token);

    internal static async Task<bool> Confirm(Func<DirectPairRequest, CancellationToken, Task<bool>>? approve,
        DirectPairRequest request, CancellationToken token)
    {
        if (approve == null) return false;
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(DirectWire.ApprovalMs);
        var approvalToken = deadline.Token;
        // UI callers marshal the prompt to their dispatcher and honor cancellation when it expires.
        var decision = Task.Run(() => approve(request, approvalToken), approvalToken);
        var expired = Task.Delay(Timeout.Infinite, approvalToken);
        try
        {
            if (await Task.WhenAny(decision, expired).ConfigureAwait(false) == decision)
                return await decision.ConfigureAwait(false);
            _ = decision.ContinueWith(t => { _ = t.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
            return false;
        }
        catch (OperationCanceledException) when (deadline.IsCancellationRequested) { return false; }
        finally { deadline.Cancel(); }
    }

    static async Task<DirectPeer> Pair(DirectIdentity identity, string name, string id, string peerName, string os,
        string[] addresses, int port, string? fingerprint, string? code,
        Func<DirectPairRequest, CancellationToken, Task<bool>>? approve, CancellationToken token)
    {
        if (id == identity.Id) throw new PairingException("This is this computer's Direct pairing link.");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(DirectWire.TimeoutMs);
        using var connection = await DirectTunnel.Open(identity, addresses, port, fingerprint, deadline.Token).ConfigureAwait(false);
        using var abort = deadline.Token.Register(connection.Abort);
        var fields = new Dictionary<string, object?>
        {
            ["mode"] = code == null ? "pair" : "pair-qr", ["v"] = DirectWire.Version,
            ["device"] = identity.Id, ["name"] = name, ["os"] = DirectWire.Os,
        };
        // Open has already verified the full QR fingerprint before the secret enters the stream.
        if (code != null) fields["code"] = code;
        await DirectWire.Write(connection.Stream, fields).ConfigureAwait(false);
        if (code == null) deadline.CancelAfter(120_000);
        using var prompt = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token);
        try
        {
            var response = DirectWire.Read(connection.Stream);
            if (code == null)
            {
                var request = new DirectPairRequest(peerName, os, DirectSas.Formatted(identity.Fingerprint, connection.Fingerprint));
                var confirm = Confirm(approve, request, prompt.Token);
                if (await Task.WhenAny(response, confirm).ConfigureAwait(false) == response)
                    CheckReply(await response.ConfigureAwait(false));
                if (!await confirm.ConfigureAwait(false))
                {
                    connection.Abort();
                    _ = response.ContinueWith(t => { _ = t.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                    throw new PairingException("Direct pairing was declined.");
                }
            }
            var reply = await response.ConfigureAwait(false);
            CheckReply(reply);
            var peer = DirectWire.Peer(reply, connection.Fingerprint);
            if (!peer.Valid || peer.Id != id) throw new PairingException("The Direct peer returned a different device identity.");
            return peer with { Addresses = addresses.ToArray(), Port = port };
        }
        finally { prompt.Cancel(); }
    }

    static void CheckReply(Dictionary<string, object?> reply)
    {
        if (DirectWire.Ok(reply)) return;
        var error = DirectWire.Field(reply, "error");
        throw new PairingException(error.Length > 0 ? error : "The Direct peer rejected pairing.");
    }
}

/// Running Direct service and the entry points for the link settings UI.
sealed class DirectPairing : IDisposable
{
    internal DirectIdentity Identity { get; }
    internal DirectPeers Peers { get; }

    readonly Func<string> name;
    readonly Action<DirectPeer> paired;
    readonly DirectServer server;
    readonly DirectMdns? discovery;

    public DirectPairing(string directory, string id, Func<string> name, Action<DirectPeer, DirectConnection> sync,
        Action<DirectPeer> paired)
    {
        this.name = name;
        this.paired = paired;
        Peers = new DirectPeers(directory);
        Identity = DirectIdentity.Open(directory, id);
        try { server = new DirectServer(Identity, Peers, name, sync); }
        catch { Identity.Dispose(); throw; }
        try { discovery = new DirectMdns(Identity, name, server.Port, () => Peers.All().Any(p => !Reached(p.Id))); }
        catch (Exception e) when (e is SocketException or NetworkInformationException)
        { SyncLog.Write("Direct discovery: " + e.Message); }
    }

    /// Invoked on a background thread. Display the name, OS and code, and return the user's choice.
    public Func<DirectPairRequest, CancellationToken, Task<bool>>? Approve
    {
        get => server.Approve;
        set => server.Approve = value;
    }

    public string CreateQrLink() => server.CreateQrLink(Pairing.Addresses());

    public DirectNearby[] NearbyDevices() => discovery?.Nearby() ?? Array.Empty<DirectNearby>();
    public void RefreshNearby() => discovery?.Look();
    /// Whether a device is linked right now. The engine sets it.
    public Func<string, bool> Reached = _ => false;

    /// Asked with the other device's id before linking one this PC hasn't linked. ClipBubble Pro sets it (Pro.cs).
    public static Func<string, bool> MayLink = _ => true;

    public Task<DirectPeer> PairNearby(DirectNearby device, Func<DirectPairRequest, CancellationToken, Task<bool>> approve,
        CancellationToken token = default)
    {
        CheckLimit(device.Id);
        return Save(DirectPairingClient.Nearby(Identity, name(), device, approve, token), token);
    }

    public Task<DirectPeer> PairQr(string link, CancellationToken token = default)
    {
        var qr = DirectQr.Parse(link);
        CheckLimit(qr.Id);
        return Save(DirectPairingClient.Scan(Identity, name(), qr, token), token);
    }

    void CheckLimit(string id)
    {
        if (Peers.ById(id) == null && !MayLink(id))
            throw new DirectException("limit", "Free ClipBubble links one device. Unlink the one you have, or get ClipBubble Pro to link them all.");
    }

    async Task<DirectPeer> Save(Task<DirectPeer> exchange, CancellationToken token)
    {
        var peer = await exchange.ConfigureAwait(false);
        token.ThrowIfCancellationRequested();
        Peers.Save(peer);
        paired(peer);
        return peer;
    }

    public DirectPeer[] LinkedDevices() => Peers.All();
    public void Unlink(string id) => Peers.Remove(id);

    internal async Task<DirectConnection> Connect(DirectPeer peer, CancellationToken token)
    {
        // The answer may come too late for this try, but the next one has it.
        RefreshNearby();
        if (NearbyDevices().FirstOrDefault(p => p.Id == peer.Id) is { } nearby)
        {
            if (nearby.Port == peer.Port)
                peer = peer with { Addresses = nearby.Addresses.Concat(peer.Addresses).Distinct().ToArray() };
            else
            {
                try
                {
                    return await DirectTunnel.Connect(Identity, peer with
                    {
                        Addresses = nearby.Addresses, Port = nearby.Port,
                    }, token).ConfigureAwait(false);
                }
                catch (Exception e) when (DirectWire.ConnectionError(e) && !token.IsCancellationRequested && peer.Addresses.Length > 0)
                { /* The last paired endpoint may still be reachable. */ }
            }
        }
        return await DirectTunnel.Connect(Identity, peer, token).ConfigureAwait(false);
    }

    public void Dispose()
    {
        discovery?.Dispose();
        server.Dispose();
        Identity.Dispose();
    }
}
