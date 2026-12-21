using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace ClipBubble;

/// A file in the data folder that only this Windows account can read: DPAPI encrypts it with the user's credentials.
sealed class DpapiVault(string path) : IProVault
{
    static readonly byte[] Entropy = Encoding.UTF8.GetBytes("studio.krnl.clipbubble.pro");

    public ProRecord? Load()
    {
        try
        {
            if (!File.Exists(path)) return null;
            var plain = ProtectedData.Unprotect(File.ReadAllBytes(path), Entropy, DataProtectionScope.CurrentUser);
            return ProRecord.Parse(Encoding.UTF8.GetString(plain));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException or ArgumentException or InvalidOperationException)
        {
            return null;
        }
    }

    public bool Save(ProRecord record)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            Store.WriteAtomic(path, ProtectedData.Protect(Encoding.UTF8.GetBytes(record.ToJson()), Entropy, DataProtectionScope.CurrentUser));
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException)
        {
            return false;
        }
    }
}

static class ProLaunch
{
    /// At launch, before anything writes: settles the tier and puts the device limit on every way of linking.
    public static ProStore Install()
    {
        var args = Environment.GetCommandLineArgs();
        var forced = Tier.Override(args, Environment.GetEnvironmentVariable("CLIPBUBBLE_PRO"), Tier.IsDevelopmentBuild);
        var store = new ProStore(new DpapiVault(Path.Combine(Paths.Dir, "pro.dat")), forced: forced);
        store.Bootstrap();
        ProStore.Shared = store;
        Pairing.MayLink = key => Tier.MayLink(LinkedDevices.Key(key));
        DirectServer.MayLink = id => Tier.MayLink(LinkedDevices.Direct(id));
        DirectPairing.MayLink = id => Tier.MayLink(LinkedDevices.Direct(id));
        return store;
    }
}
