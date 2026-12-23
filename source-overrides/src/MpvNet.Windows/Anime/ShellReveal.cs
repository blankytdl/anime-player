using System;
using System.IO;
using System.Runtime.InteropServices;

namespace MpvNet.Windows.Anime;

/// <summary>Opens the file's folder with the file selected.</summary>
public static class ShellReveal
{
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHParseDisplayName(string name, IntPtr bindCtx, out IntPtr pidl, uint sfgaoIn, out uint sfgaoOut);
    [DllImport("shell32.dll")]
    static extern int SHOpenFolderAndSelectItems(IntPtr folder, uint count, IntPtr items, uint flags);

    public static void Select(string path)
    {
        try
        {
            string full = Path.GetFullPath(path.Replace('/', '\\'));
            if (SHParseDisplayName(full, IntPtr.Zero, out IntPtr pidl, 0, out uint attributes) == 0)
            {
                try { SHOpenFolderAndSelectItems(pidl, 0, IntPtr.Zero, 0); }
                finally { Marshal.FreeCoTaskMem(pidl); }
            }
        }
        catch { }
    }
}
