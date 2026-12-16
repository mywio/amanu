using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using Amanu.Core.Dictation;
using Screen = System.Windows.Forms.Screen;

namespace Amanu.App;

/// <summary>A non-activating window: displaying or moving it must not steal the field receiving dictation.</summary>
internal sealed class DictationIndicatorWindow : Window
{
    private readonly TextBlock heading = new() { FontSize = 14, FontWeight = FontWeights.SemiBold, Foreground = Brushes.White };
    private readonly TextBlock detail = new() { FontSize = 11, Foreground = new SolidColorBrush(Color.FromRgb(190, 201, 218)), TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock timer = new() { FontSize = 12, Foreground = Brushes.White, HorizontalAlignment = HorizontalAlignment.Right };
    private readonly System.Windows.Shapes.Ellipse light = new() { Width = 10, Height = 10, Fill = Brushes.DeepSkyBlue, Margin = new Thickness(0, 0, 9, 0) };
    private readonly ProgressBar level = new() { Minimum = 0, Maximum = 1, Height = 4, Margin = new Thickness(0, 8, 0, 0), Foreground = Brushes.DeepSkyBlue, Background = new SolidColorBrush(Color.FromRgb(55, 65, 80)) };
    private readonly Button finish = new() { Content = "Done", Padding = new Thickness(10, 3, 10, 3), FontSize = 11, Focusable = false };
    private readonly Button cancel = new() { Content = "Cancel", Padding = new Thickness(10, 3, 10, 3), FontSize = 11, Margin = new Thickness(6, 0, 0, 0), Focusable = false };
    private readonly Border panel;
    private DictationSettings settings = new();
    private HwndSource? source;
    private IntPtr handle;
    private NativePoint? dragStart;
    private NativeRect original;
    private bool listening;
    private bool preview;

    public event Action? Finished;
    public event Action? Cancelled;
    public event Action<DictationSettings>? PositionChanged;

    public DictationIndicatorWindow()
    {
        Title = "Amanu Dictation";
        Width = 360; Height = 116; WindowStyle = WindowStyle.None; ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false; ShowActivated = false; Focusable = false; Topmost = true;
        AllowsTransparency = true; Background = Brushes.Transparent;
        var root = new Grid { Margin = new Thickness(14, 10, 14, 10) };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var header = new Grid { Cursor = Cursors.SizeAll };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition());
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(light); Grid.SetColumn(heading, 1); header.Children.Add(heading); Grid.SetColumn(timer, 2); header.Children.Add(timer);
        root.Children.Add(header);
        detail.Margin = new Thickness(19, 4, 0, 0); Grid.SetRow(detail, 1); root.Children.Add(detail);
        Grid.SetRow(level, 2); root.Children.Add(level);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 8, 0, 0) };
        actions.Children.Add(finish); actions.Children.Add(cancel); Grid.SetRow(actions, 3); root.Children.Add(actions);
        panel = new Border { CornerRadius = new CornerRadius(14), Background = new SolidColorBrush(Color.FromRgb(27, 34, 46)), BorderBrush = new SolidColorBrush(Color.FromRgb(76, 92, 112)), BorderThickness = new Thickness(1), Child = root };
        Content = panel;
        finish.Click += (_, _) => Finished?.Invoke();
        cancel.Click += (_, _) => { if (preview) Hide(); else Cancelled?.Invoke(); };
        header.MouseLeftButtonDown += (_, args) =>
        {
            GetCursorPos(out var cursor); GetWindowRect(handle, out original); dragStart = cursor;
            if (!header.CaptureMouse()) dragStart = null;
            args.Handled = true;
        };
        header.LostMouseCapture += (_, _) => dragStart = null;
        header.MouseMove += (_, args) =>
        {
            if (dragStart is not { } start || args.LeftButton != MouseButtonState.Pressed) return;
            GetCursorPos(out var current);
            var area = Screen.FromPoint(new System.Drawing.Point(current.X, current.Y)).WorkingArea;
            var x = Math.Clamp(original.Left + current.X - start.X, area.Left, Math.Max(area.Left, area.Right - (original.Right - original.Left)));
            var y = Math.Clamp(original.Top + current.Y - start.Y, area.Top, Math.Max(area.Top, area.Bottom - (original.Bottom - original.Top)));
            SetWindowPos(handle, new IntPtr(-1), x, y, 0, 0, 0x0010 | 0x0001);
        };
        header.MouseLeftButtonUp += (_, args) =>
        {
            if (dragStart is null) return;
            dragStart = null; header.ReleaseMouseCapture(); args.Handled = true;
            GetWindowRect(handle, out var rectangle);
            var screen = Screen.FromHandle(handle); var area = screen.WorkingArea;
            var x = (rectangle.Left - area.Left) / (double)Math.Max(1, area.Width - (rectangle.Right - rectangle.Left));
            var y = (rectangle.Top - area.Top) / (double)Math.Max(1, area.Height - (rectangle.Bottom - rectangle.Top));
            settings = settings with { IndicatorPosition = "custom", Monitor = screen.DeviceName, CustomX = Math.Clamp(x, 0, 1), CustomY = Math.Clamp(y, 0, 1) };
            Reposition();
            PositionChanged?.Invoke(settings);
        };
        SourceInitialized += (_, _) =>
        {
            handle = new WindowInteropHelper(this).Handle;
            SetWindowLongPtr(handle, -20, new IntPtr(GetWindowLongPtr(handle, -20).ToInt64() | 0x08000000 | 0x00000080));
            source = HwndSource.FromHwnd(handle); source?.AddHook(OnMessage);
        };
        Closed += (_, _) => source?.RemoveHook(OnMessage);
    }

    public void Present(DictationSettings value, string title, string message, bool isListening, bool busy, double seconds = 0, double peak = 0, bool positionPreview = false)
    {
        var relocate = settings != value || !IsVisible;
        settings = value; preview = positionPreview;
        heading.Text = title; detail.Text = message; detail.ToolTip = message;
        timer.Text = TimeSpan.FromSeconds(Math.Max(0, seconds)).ToString(seconds >= 3600 ? @"h\:mm\:ss" : @"mm\:ss");
        timer.Visibility = value.ShowTimer && isListening ? Visibility.Visible : Visibility.Collapsed;
        level.Visibility = value.ShowLevelMeter && (isListening || positionPreview) ? Visibility.Visible : Visibility.Collapsed;
        level.Value = Math.Clamp(peak, 0, 1);
        finish.Visibility = isListening ? Visibility.Visible : Visibility.Collapsed;
        cancel.Content = busy ? "Cancel" : "Close";
        if (isListening != listening)
        {
            listening = isListening;
            light.BeginAnimation(OpacityProperty, isListening ? new DoubleAnimation(1, 0.35, TimeSpan.FromSeconds(0.7)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever } : null);
            light.Fill = isListening ? Brushes.OrangeRed : Brushes.DeepSkyBlue;
        }
        Opacity = value.IndicatorOpacity;
        if (panel.LayoutTransform is not ScaleTransform scale || scale.ScaleX != value.IndicatorScale)
        {
            panel.LayoutTransform = new ScaleTransform(value.IndicatorScale, value.IndicatorScale);
            Width = 360 * value.IndicatorScale;
            Height = 116 * value.IndicatorScale;
        }
        if (!IsVisible) Show();
        if (relocate) Reposition();
    }

    private void Reposition()
    {
        if (handle == IntPtr.Zero || dragStart is not null) return;
        var screen = Screen.AllScreens.FirstOrDefault(item => item.DeviceName == settings.Monitor)
            ?? (settings.Monitor is null ? Screen.FromHandle(GetForegroundWindow()) : Screen.PrimaryScreen) ?? Screen.AllScreens[0];
        var area = screen.WorkingArea;
        var monitor = MonitorFromPoint(new NativePoint { X = area.Left, Y = area.Top }, 2);
        GetDpiForMonitor(monitor, 0, out var dpi, out _);
        if (dpi == 0) dpi = 96;
        var width = (int)Math.Ceiling(360 * settings.IndicatorScale * dpi / 96);
        var height = (int)Math.Ceiling(116 * settings.IndicatorScale * dpi / 96);
        var placement = DictationPlacement.Within(area.Left, area.Top, area.Width, area.Height, width, height,
            settings with { IndicatorMargin = settings.IndicatorMargin * dpi / 96 });
        SetWindowPos(handle, new IntPtr(-1), (int)placement.X, (int)placement.Y, width, height, 0x0010);
    }

    private IntPtr OnMessage(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message == 0x0021) { handled = true; return new IntPtr(3); } // MA_NOACTIVATE
        if (message is 0x007E or 0x02E0) Dispatcher.BeginInvoke(Reposition);
        return IntPtr.Zero;
    }

    [StructLayout(LayoutKind.Sequential)] private struct NativePoint { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] private struct NativeRect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out NativePoint point);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hwnd, out NativeRect rectangle);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll")] private static extern IntPtr SetWindowLongPtr(IntPtr hwnd, int index, IntPtr value);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromPoint(NativePoint point, uint flags);
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(IntPtr monitor, int kind, out uint x, out uint y);
}
