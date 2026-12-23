using System;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using MpvNet.Native;

namespace MpvNet.Windows.Anime;

/// <summary>Notices a frozen window or playback engine, writes hang.log and offers to close the player.</summary>
public static class HangWatchdog
{
    [DllImport("user32.dll")]
    public static extern bool SendNotifyMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int MessageBoxW(IntPtr hWnd, string text, string caption, uint type);

    static volatile bool _run;

    /// <summary>mpv command that does not wait for the engine to answer.</summary>
    public static void CommandAsync(params string[] args)
    {
        IntPtr[] p = args.Select(Marshal.StringToCoTaskMemUTF8).Append(IntPtr.Zero).ToArray();
        IntPtr root = Marshal.AllocHGlobal(IntPtr.Size * p.Length);
        Marshal.Copy(p, 0, root, p.Length);
        LibMpv.mpv_command_async(Player.Handle, 0, root);   // mpv copies the arguments before returning
        foreach (IntPtr s in p) Marshal.FreeCoTaskMem(s);
        Marshal.FreeHGlobal(root);
    }

    public static void Stop() => _run = false;

    public static void Start(Form form)
    {
        _run = true;
        new Thread(() =>
        {
            Task? core = null;
            bool uiPending = false;
            int uiStuck = 0, coreStuck = 0;
            string file = "";

            while (_run)
            {
                Thread.Sleep(1000);
                try
                {
                    // counted in ticks, not clock time: waking the PC from sleep is not a hang
                    if (!uiPending)
                    {
                        uiStuck = 0;
                        uiPending = true;
                        form.BeginInvoke(() => uiPending = false);
                    }
                    else uiStuck++;

                    if (core == null || core.IsCompleted)
                    {
                        coreStuck = 0;
                        core = Task.Run(() => { file = Player.GetPropertyString("path"); });
                    }
                    else coreStuck++;

                    if (_run && (uiStuck >= 10 || coreStuck >= 10))
                    {
                        string info = $"{DateTime.Now:u} window stuck {uiStuck}s, engine stuck {coreStuck}s, file: {file}";
                        try { File.AppendAllText(Path.Combine(AppContext.BaseDirectory, "hang.log"), info + Environment.NewLine); } catch { }
                        // 0x40034 = yes/no, warning icon, always on top
                        if (MessageBoxW(IntPtr.Zero, "The player stopped responding. Close it now?", "AnimePlayer", 0x40034) == 6)
                            System.Diagnostics.Process.GetCurrentProcess().Kill();
                        return;
                    }
                }
                catch { }
            }
        }) { IsBackground = true, Name = "hang-watchdog" }.Start();
    }
}
