using System.IO;
using System.Windows.Threading;
using Amanu.Core.Dictation;
using Amanu.Core.Recording;

namespace Amanu.App;

internal enum DictationPhase { Idle, Preparing, Listening, Processing, Result, Error }

/// <summary>One cancellable utterance at a time; settings and focus are frozen before preparation begins.</summary>
internal sealed class DictationController : IAsyncDisposable
{
    private readonly AmanuRuntime runtime;
    private readonly ModelManager models;
    private readonly Dispatcher dispatcher;
    private readonly DictationShortcuts shortcuts = new();
    private readonly DictationIndicatorWindow indicator = new();
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(80) };
    private readonly DispatcherTimer idleClock = new() { Interval = TimeSpan.FromSeconds(1) };
    private CancellationTokenSource? cancellation;
    private Task? operation;
    private TaskCompletionSource? finish;
    private DictationAudioCapture? capture;
    private DictationSpeechWorker? worker;
    private DictationSettings? activeSettings;
    private DateTimeOffset listeningAt;
    private DateTimeOffset hideAt = DateTimeOffset.MaxValue;
    private bool disposed;
    private bool limitReached;
    private string cancellationMessage = "Cancelled";

    public DictationSettingsStore Store { get; }
    public DictationSettings Settings => Store.Current;
    public DictationPhase Phase { get; private set; }
    public string Status { get; private set; } = "Dictation is off";
    public bool IsBusy => operation is not null;
    public bool IsListening => Phase == DictationPhase.Listening;
    public bool ModelReady => models.IsDictationReady(Settings.Model);
    public event EventHandler? Changed;

    public DictationController(AmanuRuntime runtime, ModelManager models, Dispatcher dispatcher)
    {
        this.runtime = runtime; this.models = models; this.dispatcher = dispatcher;
        Store = new DictationSettingsStore(Path.Combine(runtime.DataDirectory, "dictation.json")); Store.Load();
        shortcuts.Pressed += () => _ = ToggleAsync();
        shortcuts.Released += () => { if (Phase == DictationPhase.Listening) Stop(); else if (Phase == DictationPhase.Preparing) Cancel(); };
        shortcuts.Cancelled += () => Cancel();
        indicator.Finished += Stop; indicator.Cancelled += () => { if (IsBusy) Cancel(); else indicator.Hide(); };
        indicator.PositionChanged += value =>
        {
            try
            {
                Store.Save(Settings with { IndicatorPosition = "custom", Monitor = value.Monitor, CustomX = value.CustomX, CustomY = value.CustomY });
                Changed?.Invoke(this, EventArgs.Empty);
            }
            catch (Exception exception) when (exception is IOException or InvalidDataException or UnauthorizedAccessException)
            {
                if (!IsBusy) ShowResult(exception.Message, error: true);
                else
                {
                    // A failed preference write must not change the capture state: its timer,
                    // watchdog, stop command and duration cap still need to run.
                    Status = "Could not save indicator position: " + exception.Message;
                    indicator.Present(Settings, IsListening ? "Listening" : Phase == DictationPhase.Preparing ? "Preparing" : "Processing",
                        Status, IsListening, true, capture?.DurationSeconds ?? 0, capture?.Level ?? 0);
                    Changed?.Invoke(this, EventArgs.Empty);
                }
            }
        };
        clock.Tick += (_, _) => Tick(); clock.Start();
        idleClock.Tick += async (_, _) =>
        {
            if (IsBusy || worker is null || DateTimeOffset.UtcNow - worker.LastUsed < TimeSpan.FromSeconds(Settings.ModelIdleSeconds)) return;
            var idle = worker; worker = null; await idle.DisposeAsync();
        };
        idleClock.Start();
        runtime.StateChanged += OnMeetingStateChanged;
        models.Progress += OnDownloadProgress;
        try
        {
            if (Store.Error is { } error) throw new InvalidDataException(error);
            shortcuts.Configure(Settings);
            Status = Settings.Enabled ? ModelReady ? "Ready" : "Prepare a local model before dictating" : "Dictation is off";
        }
        catch (Exception exception) { Phase = DictationPhase.Error; Status = exception.Message; }
    }

    public void SaveSettings(DictationSettings value)
    {
        if (value.ValidationError() is { } problem) throw new InvalidDataException(problem);
        if (IsBusy) throw new InvalidOperationException("Finish or cancel dictation before changing settings.");
        var previous = Settings;
        shortcuts.Configure(value);
        try { Store.Save(value); }
        catch { shortcuts.Configure(previous); throw; }
        Status = value.Enabled ? ModelReady ? "Ready" : "Prepare a local model before dictating" : "Dictation is off";
        Phase = DictationPhase.Idle; hideAt = DateTimeOffset.MinValue;
        Changed?.Invoke(this, EventArgs.Empty);
    }

    public void CaptureShortcut(bool value) => shortcuts.Suspend(value);

    public void PreviewPosition()
    {
        if (IsBusy) return;
        hideAt = DateTimeOffset.MaxValue;
        indicator.Present(Settings, "Drag to position", "Drag this header anywhere. Your position is saved.", false, false, positionPreview: true);
    }

    public Task ToggleAsync()
    {
        if (disposed) return Task.CompletedTask;
        if (IsListening) { Stop(); return Task.CompletedTask; }
        if (IsBusy) { Cancel(); return Task.CompletedTask; }
        if (!Settings.Enabled) { ShowResult("Enable local dictation in Settings → Dictation.", error: true); return Task.CompletedTask; }
        if (Store.Error is { } error) { ShowResult(error, error: true); return Task.CompletedTask; }
        if (!ModelReady) { ShowResult("Prepare the selected local model in Settings → Dictation before speaking.", error: true); return Task.CompletedTask; }
        if (runtime.State.IsRecording) { ShowResult("Finish the meeting recording before using dictation.", error: true); return Task.CompletedTask; }
        return Begin(prepareOnly: false);
    }

    public Task PrepareModelAsync() => IsBusy || disposed ? Task.CompletedTask : Begin(prepareOnly: true);

    private Task Begin(bool prepareOnly)
    {
        cancellation = new CancellationTokenSource(); cancellationMessage = "Cancelled";
        activeSettings = Settings; finish = new(TaskCreationOptions.RunContinuationsAsynchronously); limitReached = false;
        var target = !prepareOnly && Settings.Output == "insertAtCursor" ? DictationTextTarget.Capture() : null;
        // Yield once so operation is set before an immediate validation failure reaches the finally block.
        operation = RunAsync(prepareOnly, target, cancellation.Token);
        Changed?.Invoke(this, EventArgs.Empty);
        return operation;
    }

    private async Task RunAsync(bool prepareOnly, DictationTextTarget? target, CancellationToken token)
    {
        await Task.Yield();
        var settings = activeSettings!;
        DictationAudio audio = default;
        IDisposable? cpu = null;
        var discardWorker = false;
        try
        {
            SetPhase(DictationPhase.Preparing, prepareOnly ? "Preparing local model — microphone is off" : "Loading local model — microphone is off");
            await models.EnsureDictationReadyAsync(settings.Model, token);
            if (prepareOnly) { ShowResult("Model downloaded and verified. Ready for local dictation."); return; }
            cpu = await models.CpuTranscription.EnterLiveAsync(token);
            var modelPath = models.ModelPath(settings.Model);
            if (worker is not null && worker.ModelKey != DictationSpeechWorker.Key(modelPath, settings.Language, settings.Threads))
            { await worker.DisposeAsync(); worker = null; }
            worker ??= await DictationSpeechWorker.CreateAsync(models.LiveRuntimeDirectory, modelPath, settings.Language, settings.Threads, token);
            token.ThrowIfCancellationRequested();
            if (settings.AudioCues) await DictationCue.PlayAsync(settings.StartSound, settings.CueVolume, token);
            token.ThrowIfCancellationRequested();
            capture = new DictationAudioCapture(settings.MaximumSamples);
            await capture.StartAsync(settings.MicrophoneId, token);
            listeningAt = DateTimeOffset.UtcNow;
            SetPhase(DictationPhase.Listening, settings.Activation == "hold" ? "Release the shortcut to transcribe" : "Press the shortcut again when finished");
            await finish!.Task.WaitAsync(token);
            SetPhase(DictationPhase.Processing, limitReached ? "Limit reached · transcribing captured speech" : "Transcribing on this computer");
            audio = await capture.FinishAsync();
            await capture.DisposeAsync(); capture = null;
            token.ThrowIfCancellationRequested();
            if (settings.AudioCues) await DictationCue.PlayAsync(settings.StopSound, settings.CueVolume, token);
            if (audio.DurationSeconds < 0.15 || !audio.HasSignal) { ShowResult("No speech captured. Clipboard unchanged."); return; }
            var text = await worker.TranscribeAsync(audio, token);
            token.ThrowIfCancellationRequested();
            if (string.IsNullOrWhiteSpace(text)) { ShowResult("No speech recognized. Clipboard unchanged."); return; }
            var delivered = await DictationTextTarget.DeliverAsync(text, settings.Output == "insertAtCursor", target, token);
            token.ThrowIfCancellationRequested();
            ShowResult(delivered + (limitReached ? " · duration or buffer limit reached" : ""));
        }
        catch (OperationCanceledException) { discardWorker = true; ShowResult(cancellationMessage); }
        catch (Exception exception)
        {
            discardWorker = true;
            ShowResult(token.IsCancellationRequested ? cancellationMessage : exception.Message, error: !token.IsCancellationRequested);
        }
        finally
        {
            if (audio.Samples is not null) Array.Clear(audio.Samples);
            if (capture is not null)
            {
                try { await capture.DisposeAsync(); }
                catch (Exception exception) { if (!disposed) ShowResult(exception.Message, error: true); }
                capture = null;
            }
            try
            {
                if (discardWorker && worker is not null) { var current = worker; worker = null; await current.DisposeAsync(); }
            }
            finally
            {
                cpu?.Dispose();
                cancellation?.Dispose(); cancellation = null; finish = null; activeSettings = null; operation = null;
                Changed?.Invoke(this, EventArgs.Empty);
            }
        }
    }

    public void Stop() { if (IsListening) finish?.TrySetResult(); }

    public void Cancel(string message = "Cancelled")
    {
        if (!IsBusy) { indicator.Hide(); return; }
        cancellationMessage = message;
        cancellation?.Cancel(); worker?.Cancel();
    }

    private void Tick()
    {
        if (disposed) return;
        if (IsListening && capture is not null)
        {
            if (capture.Error is { } error) { finish?.TrySetException(error); return; }
            if (capture.SecondsSincePacket > 5) { finish?.TrySetException(new IOException("The microphone stopped delivering audio. Check its connection and Windows microphone privacy settings.")); return; }
            var elapsed = (DateTimeOffset.UtcNow - listeningAt).TotalSeconds;
            if (capture.IsFull || elapsed >= activeSettings!.MaxDurationSeconds) { limitReached = true; Stop(); }
            indicator.Present(Settings, "Listening", Status, true, true, elapsed, capture.Level);
        }
        if (!IsBusy && DateTimeOffset.UtcNow >= hideAt) { indicator.Hide(); hideAt = DateTimeOffset.MaxValue; }
    }

    private void SetPhase(DictationPhase phase, string message)
    {
        Phase = phase; Status = message; hideAt = DateTimeOffset.MaxValue;
        if (!disposed) indicator.Present(Settings, phase switch { DictationPhase.Preparing => "Preparing", DictationPhase.Listening => "Listening", _ => "Processing" }, message, phase == DictationPhase.Listening, true);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void ShowResult(string message, bool error = false)
    {
        Phase = error ? DictationPhase.Error : DictationPhase.Result; Status = message;
        hideAt = DateTimeOffset.UtcNow.AddSeconds(error ? Math.Max(8, Settings.ResultDisplaySeconds) : Settings.ResultDisplaySeconds);
        if (!disposed && (error || Settings.ResultDisplaySeconds > 0)) indicator.Present(Settings, error ? "Dictation needs attention" : "Dictation", message, false, false);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void OnMeetingStateChanged(object? sender, RecordingState state)
    {
        if (state.IsRecording) dispatcher.InvokeAsync(() => { if (IsBusy) Cancel("Meeting started — dictation cancelled"); });
    }

    private void OnDownloadProgress(object? sender, DownloadProgress progress)
    {
        dispatcher.InvokeAsync(() =>
        {
            if (Phase == DictationPhase.Preparing && activeSettings is { } value && progress.Item == $"Model {value.Model}")
                SetPhase(DictationPhase.Preparing, $"Downloading local model · {progress.Percentage}% · microphone is off");
        });
    }

    public async ValueTask DisposeAsync()
    {
        if (disposed) return;
        disposed = true; clock.Stop(); idleClock.Stop();
        runtime.StateChanged -= OnMeetingStateChanged; models.Progress -= OnDownloadProgress;
        Cancel(); shortcuts.Dispose(); indicator.Close();
        if (operation is { } active) await active;
        if (worker is not null) { await worker.DisposeAsync(); worker = null; }
    }

    /// <summary>The dispatcher cannot be awaited once Windows has begun closing the application.</summary>
    public void AbortForExit()
    {
        if (disposed) return;
        disposed = true; clock.Stop(); idleClock.Stop();
        runtime.StateChanged -= OnMeetingStateChanged; models.Progress -= OnDownloadProgress;
        cancellation?.Cancel(); worker?.Cancel(); shortcuts.Dispose(); indicator.Close();
        if (capture is { } current) _ = current.DisposeAsync();
    }
}
