using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Text;

namespace Amanu.App;

/// <summary>Insertion is opt-in and only attempted when the original editable selection can still be verified.</summary>
internal sealed class DictationTextTarget
{
    private readonly IntPtr window;
    private readonly int[] identity;
    private readonly TextPatternRange selection;
    private DictationTextTarget(IntPtr window, int[] identity, TextPatternRange selection)
        => (this.window, this.identity, this.selection) = (window, identity, selection);

    private static bool ExternalWindow(IntPtr handle) =>
        handle != IntPtr.Zero && GetWindowThreadProcessId(handle, out var pid) != 0 && pid != Environment.ProcessId;

    public static IntPtr ForegroundWindow() => GetForegroundWindow();

    public static async Task<DictationTextTarget?> CaptureAsync(IntPtr foreground, CancellationToken token)
    {
        if (!ExternalWindow(foreground)) return null;
        try
        {
            return await Task.Run(() => Capture(foreground), token).WaitAsync(TimeSpan.FromSeconds(1), token);
        }
        catch (TimeoutException) { return null; }
    }

    private static DictationTextTarget? Capture(IntPtr window)
    {
        try
        {
            if (window != GetForegroundWindow()) return null;
            var element = AutomationElement.FocusedElement;
            if (window == IntPtr.Zero || element is null || element.Current.ProcessId == Environment.ProcessId || element.Current.IsPassword || !element.Current.IsEnabled
                || !element.TryGetCurrentPattern(TextPattern.Pattern, out var pattern)) return null;
            var text = (TextPattern)pattern;
            var selections = text.GetSelection();
            if (selections.Length != 1 || !Equals(text.DocumentRange.GetAttributeValue(TextPattern.IsReadOnlyAttribute), false)) return null;
            return GetForegroundWindow() == window ? new(window, element.GetRuntimeId(), selections[0].Clone()) : null;
        }
        catch (Exception exception) when (exception is ElementNotAvailableException or InvalidOperationException or COMException) { return null; }
    }

    private bool IsStillFocused()
    {
        try
        {
            if (GetForegroundWindow() != window || !ExternalWindow(window)) return false;
            var element = AutomationElement.FocusedElement;
            if (element is null || element.Current.ProcessId == Environment.ProcessId || element.Current.IsPassword || !element.Current.IsEnabled || !element.Current.HasKeyboardFocus
                || !Automation.Compare(element.GetRuntimeId(), identity)
                || !element.TryGetCurrentPattern(TextPattern.Pattern, out var pattern)) return false;
            var text = (TextPattern)pattern;
            if (!Equals(text.DocumentRange.GetAttributeValue(TextPattern.IsReadOnlyAttribute), false)) return false;
            var selections = text.GetSelection();
            return selections.Length == 1
                && selection.CompareEndpoints(TextPatternRangeEndpoint.Start, selections[0], TextPatternRangeEndpoint.Start) == 0
                && selection.CompareEndpoints(TextPatternRangeEndpoint.End, selections[0], TextPatternRangeEndpoint.End) == 0;
        }
        catch (Exception exception) when (exception is ElementNotAvailableException or InvalidOperationException or COMException) { return false; }
    }

    public static async Task<string> DeliverAsync(string text, bool insert, DictationTextTarget? target, CancellationToken token,
        Func<bool>? mayInsert = null)
    {
        // Clipboard access is retried for other apps holding it briefly; no transcript is logged or retained as history.
        for (var attempt = 0; ; attempt++)
        {
            token.ThrowIfCancellationRequested();
            try { Clipboard.SetText(text, TextDataFormat.UnicodeText); break; }
            catch (ExternalException) when (attempt < 4) { await Task.Delay(60, token); }
        }
        var clipboardVersion = GetClipboardSequenceNumber();
        if (!insert || mayInsert?.Invoke() == false) return "Copied to clipboard";
        if (target is null) return "Copied — paste into your text field";
        for (var attempt = 0; attempt < 20 && ModifiersDown(); attempt++) await Task.Delay(25, token);
        token.ThrowIfCancellationRequested();
        bool focused;
        try { focused = await Task.Run(target.IsStillFocused, token).WaitAsync(TimeSpan.FromSeconds(1), token); }
        catch (TimeoutException) { return "Copied — paste into your text field"; }
        token.ThrowIfCancellationRequested();
        if (!focused || ModifiersDown() || GetForegroundWindow() != target.window ||
            GetClipboardSequenceNumber() != clipboardVersion)
            return "Copied — focus or clipboard changed; paste when ready";
        // A meeting can start during clipboard retries, modifier release, or the
        // cross-process focus checks. Consult its reservation just before SendInput.
        if (mayInsert?.Invoke() == false) return "Copied — meeting started; paste when ready";
        var input = new[] { Key(0x11, false), Key(0x56, false), Key(0x56, true), Key(0x11, true) };
        if (SendInput((uint)input.Length, input, Marshal.SizeOf<Input>()) != input.Length)
        {
            // Release keys even if an elevated application rejected the event batch.
            var release = new[] { Key(0x56, true), Key(0x11, true) };
            SendInput((uint)release.Length, release, Marshal.SizeOf<Input>());
            return "Copied — this app requires manual paste";
        }
        return "Paste sent · text also copied";
    }

    private static bool ModifiersDown() => new[] { 0x10, 0x11, 0x12, 0x5B, 0x5C }
        .Any(key => (DictationShortcuts.GetAsyncKeyState(key) & 0x8000) != 0);
    private static Input Key(ushort key, bool up) => new() { type = 1, data = new InputUnion { keyboard = new KeyboardInput { key = key, flags = up ? 2u : 0u } } };
    [StructLayout(LayoutKind.Sequential)] private struct Input { public uint type; public InputUnion data; }
    [StructLayout(LayoutKind.Explicit)] private struct InputUnion
    {
        [FieldOffset(0)] public KeyboardInput keyboard;
        // INPUT's union must retain MOUSEINPUT's 32-byte size on 64-bit Windows.
        [FieldOffset(0)] public MouseInput mouse;
    }
    [StructLayout(LayoutKind.Sequential)] private struct KeyboardInput { public ushort key, scan; public uint flags, time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] private struct MouseInput { public int x, y; public uint data, flags, time; public UIntPtr extra; }
    [DllImport("user32.dll")] private static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint processId);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", SetLastError = true)] private static extern uint SendInput(uint count, Input[] input, int size);
}
