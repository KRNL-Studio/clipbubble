using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace ClipBubble.SyncTests
{
    static class Native
    {
        /// The app binds Windows' own SQLite; elsewhere the system one has the same API.
        [ModuleInitializer]
        internal static void Init() => NativeLibrary.SetDllImportResolver(typeof(Native).Assembly, (name, _, _) =>
            name == "winsqlite3.dll" && !OperatingSystem.IsWindows()
                ? NativeLibrary.Load(OperatingSystem.IsMacOS() ? "libsqlite3.dylib" : "libsqlite3.so.0")
                : IntPtr.Zero);
    }
}
