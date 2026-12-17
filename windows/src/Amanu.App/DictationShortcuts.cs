using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Threading;
using Amanu.Core.Dictation;

namespace Amanu.App;

/// <summary>Windows reserves the chosen combinations; key-up polling runs only for an active hold gesture.</summary>
internal sealed class DictationShortcuts : IDisposable
{
    private readonly HwndSource source;
    private readonly DispatcherTimer releaseTimer = new() { Interval = TimeSpan.FromMilliseconds(20) };
    private DictationSettings settings = new();
    private bool held;
    private bool suspended;
    public event Action? Pressed;
    public event Action? Released;
    public event Action? Cancelled;

    public DictationShortcuts()
    {
        source = new HwndSource(new HwndSourceParameters("Amanu dictation shortcuts") { ParentWindow = new IntPtr(-3), Width = 0, Height = 0 });
        source.AddHook(OnMessage);
        releaseTimer.Tick += (_, _) =>
        {
            if (held && (GetAsyncKeyState(settings.Shortcut.Key) & 0x8000) == 0)
            {
                held = false; releaseTimer.Stop(); Released?.Invoke();
            }
        };
    }

    public void Configure(DictationSettings value)
    {
        var previous = settings;
        Unregister();
        try { Register(value); settings = value; }
        catch
        {
            Unregister();
            try { Register(previous); } catch (Win32Exception) { }
            throw;
        }
    }

    public void Suspend(bool value)
    {
        suspended = value;
        Unregister();
        if (!value) Register(settings);
    }

    private void Register(DictationSettings value)
    {
        if (!value.Enabled || suspended) return;
        if (!RegisterHotKey(source.Handle, 1, value.Shortcut.Modifiers | 0x4000, (uint)value.Shortcut.Key))
            throw new Win32Exception(Marshal.GetLastWin32Error(), $"{value.Shortcut.Display} is already in use. Choose another dictation shortcut.");
        if (!RegisterHotKey(source.Handle, 2, value.CancelShortcut.Modifiers | 0x4000, (uint)value.CancelShortcut.Key))
        {
            var error = Marshal.GetLastWin32Error();
            Unregister();
            throw new Win32Exception(error, $"{value.CancelShortcut.Display} is already in use. Choose another cancel shortcut.");
        }
    }

    private void Unregister()
    {
        UnregisterHotKey(source.Handle, 1); UnregisterHotKey(source.Handle, 2);
        held = false; releaseTimer.Stop();
    }

    private IntPtr OnMessage(IntPtr window, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message != 0x0312) return IntPtr.Zero;
        handled = true;
        if (wParam.ToInt32() == 2) Cancelled?.Invoke();
        else if (!held)
        {
            if (settings.Activation == "hold") { held = true; releaseTimer.Start(); }
            Pressed?.Invoke();
        }
        return IntPtr.Zero;
    }

    public void Dispose() { Unregister(); source.RemoveHook(OnMessage); source.Dispose(); }
    [DllImport("user32.dll", SetLastError = true)] private static extern bool RegisterHotKey(IntPtr hwnd, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(IntPtr hwnd, int id);
    [DllImport("user32.dll")] internal static extern short GetAsyncKeyState(int key);
}
