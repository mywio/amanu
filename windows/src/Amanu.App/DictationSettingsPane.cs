using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Amanu.Core.Dictation;
using NAudio.CoreAudioApi;

namespace Amanu.App;

internal sealed class DictationSettingsPane
{
    private readonly DictationController controller;
    public StackPanel View { get; } = new() { Margin = new Thickness(Ui.Gutter) };
    private readonly StackPanel controls = new();
    private readonly TextBlock status = Ui.Status();
    private readonly CheckBox enabled = new() { Content = "Enable local dictation" };
    private readonly ComboBox model, microphone, activation, output, position, monitor, startSound, stopSound;
    private readonly TextBox language, duration, buffer, idle, threads, opacity, scale, margin, cueVolume, resultTime, customX, customY;
    private readonly CheckBox timer = new() { Content = "Show elapsed time" }, meter = new() { Content = "Show microphone level" }, cues = new() { Content = "Play recording sounds" };
    private readonly Button shortcut = new(), cancelShortcut = new(), prepare;
    private readonly Button save;
    private readonly Button copyLast;
    private DictationShortcut shortcutValue, cancelValue;
    private Button? recordingShortcut;

    private sealed record Choice(string Id, string Name) { public override string ToString() => Name; }

    public DictationSettingsPane(DictationController controller)
    {
        this.controller = controller;
        var value = controller.Settings;
        shortcutValue = value.Shortcut; cancelValue = value.CancelShortcut;
        enabled.IsChecked = value.Enabled;
        View.Children.Add(Ui.Heading("Local dictation"));
        View.Children.Add(Ui.Detail("Speak, stop, and receive text. Microphone audio stays in memory and is discarded after transcription or cancellation. Dictation does not create a recording or transcript history."));
        status.Margin = new Thickness(0, 12, 0, 14); View.Children.Add(status);
        copyLast = Ui.Button("Copy last dictation", async () => await controller.CopyLastAsync());
        View.Children.Add(Ui.Box(Ui.Row(null, Ui.Title("Last dictation"),
            Ui.Detail("The latest recognized text is kept in memory until Amanu quits or another dictation replaces it. If a meeting interrupts you, capture stops and the captured speech finishes to the clipboard without pasting into the call."), copyLast)));
        View.Children.Add(controls);
        controls.Children.Add(Ui.Section("Dictation", Ui.Box(Ui.Row(enabled, Ui.Title("Available everywhere"), Ui.Detail("Use your shortcut in another app. A model is downloaded once; recognition then runs on this computer.")))));

        model = Combo([new("whisper", "Whisper turbo · multilingual"), new("parakeet", "Parakeet v3 · multilingual"), new("gigaam", "GigaAM v3 · Russian")], value.Model);
        language = Text(value.Language);
        microphone = Combo(Microphones(), value.MicrophoneId ?? "");
        threads = Text(value.Threads); idle = Text(value.ModelIdleSeconds);
        prepare = Ui.Button("Save & prepare model", async () =>
        {
            if (!TrySave()) return;
            await controller.PrepareModelAsync();
        });
        controls.Children.Add(Ui.Section("Speech model", Ui.Box(
            Row("Local model", model, "Uses Amanu’s verified model downloads. Model size is separate from the audio buffer."),
            Row("Language", language, "auto detects language; use en, de, fr, or another code supported by the model."),
            Row("Microphone", microphone, "System default follows device changes; selecting a device requires it to remain connected."),
            Row("CPU threads", threads, "1–64. Fewer threads leave more capacity for your other applications."),
            Row("Keep model loaded (seconds)", idle, "0–3600. Set 0 to release model memory after every dictation."),
            Ui.Row(null, Ui.Title("Prepare before speaking"), Ui.Detail("Download and verify your model here. The microphone stays off while preparing or loading."), prepare))));

        activation = Combo([new("toggle", "Press to start / press to stop"), new("hold", "Hold to talk")], value.Activation);
        output = Combo([new("clipboard", "Copy to clipboard"), new("insertAtCursor", "Paste into original text field")], value.Output);
        shortcut.Content = shortcutValue.Display; cancelShortcut.Content = cancelValue.Display;
        shortcut.MinWidth = cancelShortcut.MinWidth = 180;
        shortcut.Click += (_, _) => BeginShortcut(shortcut);
        cancelShortcut.Click += (_, _) => BeginShortcut(cancelShortcut);
        View.PreviewKeyDown += CaptureKey;
        shortcut.LostKeyboardFocus += (_, _) => { if (recordingShortcut == shortcut) EndShortcut(); };
        cancelShortcut.LostKeyboardFocus += (_, _) => { if (recordingShortcut == cancelShortcut) EndShortcut(); };
        View.Unloaded += (_, _) => EndShortcut();
        View.PreviewMouseDown += (_, args) =>
        {
            if (recordingShortcut is not null && !recordingShortcut.IsMouseOver) EndShortcut();
        };
        controls.Children.Add(Ui.Section("Shortcuts and output", Ui.Box(
            Row("Start / stop shortcut", shortcut, "Select, then press a key with Ctrl, Alt, or Win. Escape cancels shortcut editing."),
            Row("Activation", activation, "In hold mode, release stops capture. Releasing while loading cancels without recording."),
            Row("Cancel shortcut", cancelShortcut, "Discard this utterance during preparation, listening, or processing."),
            Row("Send text to", output, "Insertion requires the original editable selection to remain focused. Otherwise text stays on the clipboard for manual paste. Protected fields never receive an automatic paste."))));

        duration = Text(value.MaxDurationSeconds); buffer = Text(value.MaxBufferMB);
        controls.Children.Add(Ui.Section("Audio limits", Ui.Box(
            Row("Maximum duration (seconds)", duration, "5–3600. At the limit, capture stops and the captured speech is transcribed."),
            Row("Audio buffer (MB)", buffer, "1–512 MB. The first limit reached wins. Earlier speech is never overwritten. 16 kHz mono float audio uses about 3.84 MB per minute."))));

        position = Combo(DictationSettings.Positions.Select(id => new Choice(id, CultureInfo.CurrentCulture.TextInfo.ToTitleCase(id.Replace('-', ' ')))).ToArray(), value.IndicatorPosition);
        monitor = Combo(new[] { new Choice("", "Display containing the focused app") }.Concat(System.Windows.Forms.Screen.AllScreens.Select(screen => new Choice(screen.DeviceName, screen.DeviceName + (screen.Primary ? " (main)" : "")))).ToArray(), value.Monitor ?? "");
        customX = Text(value.CustomX * 100); customY = Text(value.CustomY * 100);
        opacity = Text(value.IndicatorOpacity * 100); scale = Text(value.IndicatorScale * 100); margin = Text(value.IndicatorMargin);
        timer.IsChecked = value.ShowTimer; meter.IsChecked = value.ShowLevelMeter;
        resultTime = Text(value.ResultDisplaySeconds);
        var preview = Ui.Button("Save & position indicator", () => { if (TrySave()) controller.PreviewPosition(); });
        controls.Children.Add(Ui.Section("Listening and processing indicator", Ui.Box(
            Row("Position", position, "Choose one of nine anchors, or Custom. Dragging the header always saves a custom position."),
            Row("Display", monitor, "A disconnected display falls back to the main display; placement remains within the work area."),
            Row("Custom horizontal (%)", customX, "0 = left; 100 = right. Used only for a custom position."),
            Row("Custom vertical (%)", customY, "0 = top; 100 = bottom. Used only for a custom position."),
            Row("Opacity (%)", opacity, "25–100"), Row("Scale (%)", scale, "75–200"), Row("Edge margin (pixels)", margin, "0–200; applies to preset positions."),
            Ui.Row(timer, Ui.Title("Elapsed time")), Ui.Row(meter, Ui.Title("Audio level")),
            Row("Show result for (seconds)", resultTime, "0–60. The status also remains available here after the indicator disappears."),
            Ui.Row(null, Ui.Title("Move it out of your way"), Ui.Detail("The indicator does not take keyboard focus. Drag its header, then close the preview."), preview))));

        cues.IsChecked = value.AudioCues; cueVolume = Text(value.CueVolume * 100);
        startSound = Combo(SoundChoices(), value.StartSound); stopSound = Combo(SoundChoices(), value.StopSound);
        controls.Children.Add(Ui.Section("Recording sounds", Ui.Box(
            Ui.Row(cues, Ui.Title("Audible start and stop"), Ui.Detail("Start plays before the microphone opens; stop plays after it closes.")),
            Row("Volume (%)", cueVolume, "0–100, relative to your Windows output volume."),
            Row("Start sound", startSound), Row("Stop sound", stopSound))));
        save = Ui.Button("Save dictation settings", () => TrySave(), accent: true);
        save.HorizontalAlignment = HorizontalAlignment.Right;
        View.Children.Add(save);
        View.Children.Add(Ui.Detail(controller.Store.Path));
        controller.Changed += OnChanged;
        Refresh();
    }

    private static Choice[] SoundChoices() => [new("soft", "Soft tone"), new("bright", "Bright tone"), new("none", "None")];

    private static Choice[] Microphones()
    {
        var choices = new List<Choice> { new("", "System default microphone") };
        try
        {
            using var devices = new MMDeviceEnumerator();
            foreach (var device in devices.EnumerateAudioEndPoints(DataFlow.Capture, DeviceState.Active))
            {
                using (device) choices.Add(new(device.ID, device.FriendlyName));
            }
        }
        catch (Exception exception) when (exception is System.Runtime.InteropServices.COMException or InvalidOperationException) { }
        return choices.ToArray();
    }

    private static ComboBox Combo(Choice[] choices, string selected)
    {
        var combo = new ComboBox { MinWidth = 210, MaxWidth = 285, ItemsSource = choices };
        if (!choices.Any(choice => choice.Id == selected))
            combo.ItemsSource = choices = [.. choices, new(selected, selected + " (unavailable)")];
        combo.SelectedItem = choices.First(choice => choice.Id == selected);
        return combo;
    }

    private static TextBox Text(object value) => new() { Text = Convert.ToString(value, CultureInfo.CurrentCulture) ?? "", Width = 180, Padding = new Thickness(5) };
    private static Grid Row(string label, UIElement control, string? help = null) => Ui.Row(null, Ui.Title(label), help is null ? null : Ui.Detail(help), control);
    private static string Selected(ComboBox combo) => ((Choice)combo.SelectedItem).Id;
    private static double Number(TextBox box, string name) => double.TryParse(box.Text, NumberStyles.Float, CultureInfo.CurrentCulture, out var value)
        ? value : throw new InvalidDataException($"Enter a number for {name}.");

    private bool TrySave()
    {
        EndShortcut();
        try
        {
            var threadCount = Number(threads, "CPU threads");
            if (!double.IsFinite(threadCount) || threadCount != Math.Truncate(threadCount)) throw new InvalidDataException("CPU threads must be a whole number.");
            controller.SaveSettings(controller.Settings with
            {
                Enabled = enabled.IsChecked == true, Model = Selected(model), Language = language.Text.Trim().ToLowerInvariant(),
                MicrophoneId = Selected(microphone) is { Length: > 0 } device ? device : null,
                Shortcut = shortcutValue, CancelShortcut = cancelValue, Activation = Selected(activation), Output = Selected(output),
                MaxDurationSeconds = Number(duration, "maximum duration"), MaxBufferMB = Number(buffer, "audio buffer"),
                Threads = checked((int)threadCount), ModelIdleSeconds = Number(idle, "model idle time"),
                IndicatorPosition = Selected(position), Monitor = Selected(monitor) is { Length: > 0 } display ? display : null,
                CustomX = Number(customX, "custom horizontal position") / 100, CustomY = Number(customY, "custom vertical position") / 100,
                IndicatorOpacity = Number(opacity, "opacity") / 100, IndicatorScale = Number(scale, "scale") / 100, IndicatorMargin = Number(margin, "margin"),
                ShowTimer = timer.IsChecked == true, ShowLevelMeter = meter.IsChecked == true,
                AudioCues = cues.IsChecked == true, CueVolume = Number(cueVolume, "sound volume") / 100,
                StartSound = Selected(startSound), StopSound = Selected(stopSound), ResultDisplaySeconds = Number(resultTime, "result duration"),
            });
            status.Text = "Dictation settings saved.";
            return true;
        }
        catch (Exception exception) when (exception is IOException or InvalidDataException or UnauthorizedAccessException or InvalidOperationException or OverflowException or System.ComponentModel.Win32Exception)
        {
            status.Text = exception.Message; return false;
        }
    }

    private void BeginShortcut(Button button)
    {
        EndShortcut(); controller.CaptureShortcut(true); recordingShortcut = button;
        button.Content = "Press shortcut…";
        if (!button.Focus()) EndShortcut();
    }

    private void CaptureKey(object sender, KeyEventArgs args)
    {
        if (recordingShortcut is null) return;
        args.Handled = true;
        var key = args.Key == Key.System ? args.SystemKey : args.Key;
        if (key == Key.Escape && Keyboard.Modifiers == ModifierKeys.None) { EndShortcut(); return; }
        var value = new DictationShortcut(KeyInterop.VirtualKeyFromKey(key), (uint)Keyboard.Modifiers, key.ToString());
        if (!value.IsValid) return;
        if (recordingShortcut == shortcut) shortcutValue = value; else cancelValue = value;
        EndShortcut();
    }

    private void EndShortcut()
    {
        if (recordingShortcut is null) return;
        recordingShortcut = null;
        shortcut.Content = shortcutValue.Display; cancelShortcut.Content = cancelValue.Display;
        try { controller.CaptureShortcut(false); }
        catch (System.ComponentModel.Win32Exception exception) { status.Text = exception.Message; }
    }

    private void OnChanged(object? sender, EventArgs args) => View.Dispatcher.InvokeAsync(Refresh);

    private void Refresh()
    {
        status.Text = controller.Store.Error ?? controller.Status;
        controls.IsEnabled = !controller.IsBusy; save.IsEnabled = !controller.IsBusy;
        copyLast.IsEnabled = controller.LastText is not null;
        prepare.Content = controller.ModelReady ? "Save & verify model" : "Save & download model";
        // Position changes are made by dragging the live indicator, outside this pane.
        var settings = controller.Settings;
        if (settings.IndicatorPosition == "custom" && recordingShortcut is null)
        {
            position.SelectedItem = ((IEnumerable<Choice>)position.ItemsSource).First(choice => choice.Id == "custom");
            customX.Text = (settings.CustomX * 100).ToString("0.###", CultureInfo.CurrentCulture);
            customY.Text = (settings.CustomY * 100).ToString("0.###", CultureInfo.CurrentCulture);
            monitor.SelectedItem = ((IEnumerable<Choice>)monitor.ItemsSource).FirstOrDefault(choice => choice.Id == (settings.Monitor ?? "")) ?? monitor.Items[0];
        }
    }

    public void Detach() { EndShortcut(); controller.Changed -= OnChanged; View.PreviewKeyDown -= CaptureKey; }
}
