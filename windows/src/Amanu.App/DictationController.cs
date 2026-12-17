using System.Diagnostics;
using System.IO;
using System.Windows.Threading;
using Amanu.Core.Dictation;

namespace Amanu.App;

internal enum DictationPhase { Idle, Preparing, Listening, Processing, Result, Error }

/// <summary>One cancellable utterance at a time; settings and focus are frozen before preparation begins.</summary>
internal sealed class DictationController : IAsyncDisposable
{
    private readonly AmanuRuntime? runtime;
    private readonly Func<bool> meetingBusy;
    private readonly DictationServices services;
    private readonly ModelManager models;
    private readonly Dispatcher dispatcher;
    private readonly DictationShortcuts? shortcuts;
    private readonly DictationIndicatorWindow? indicator;
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(80) };
    private readonly DispatcherTimer idleClock = new() { Interval = TimeSpan.FromSeconds(1) };
    private CancellationTokenSource? cancellation;
    private CancellationTokenSource? cueCancellation;
    private Task? operation;
    private TaskCompletionSource? finish, microphoneReleased;
    private IDictationAudioCapture? capture;
    private IDictationSpeechWorker? worker;
    private DictationSettings? activeSettings;
    private long listeningAt;
    private DateTimeOffset hideAt = DateTimeOffset.MaxValue;
    private bool disposed;
    private bool limitReached, meetingInterrupted, captureRequested;
    private string cancellationMessage = "Cancelled";

    public DictationSettingsStore Store { get; }
    public DictationSettings Settings => Store.Current;
    public DictationPhase Phase { get; private set; }
    public string Status { get; private set; } = "Dictation is off";
    public bool IsBusy => operation is not null;
    public bool IsListening => Phase == DictationPhase.Listening;
    public bool ModelReady => models.IsDictationReady(Settings.Model);
    public string? LastText { get; private set; }
    public event EventHandler? Changed;

    public DictationController(AmanuRuntime runtime, ModelManager models, Dispatcher dispatcher)
        : this(runtime.DataDirectory, models, dispatcher, () => runtime.MeetingCaptureBusy, new DictationServices(models), desktop: true)
    {
        this.runtime = runtime;
        runtime.BeforeMeetingCapture = BeforeMeetingCaptureAsync;
    }

    internal DictationController(string dataDirectory, ModelManager models, Dispatcher dispatcher,
        Func<bool> meetingBusy, DictationServices services, bool desktop = false)
    {
        this.models = models; this.dispatcher = dispatcher;
        this.meetingBusy = meetingBusy; this.services = services;
        Store = new DictationSettingsStore(Path.Combine(dataDirectory, "dictation.json")); Store.Load();
        if (desktop)
        {
            shortcuts = new(); indicator = new();
            AttachDesktop(shortcuts, indicator);
        }
        clock.Tick += (_, _) => Tick();
        if (desktop) clock.Start();
        idleClock.Tick += async (_, _) =>
        {
            if (IsBusy || worker is null || DateTimeOffset.UtcNow - worker.LastUsed < TimeSpan.FromSeconds(Settings.ModelIdleSeconds)) return;
            var idle = worker; worker = null; await idle.DisposeAsync();
        };
        if (desktop) idleClock.Start();
        models.Progress += OnDownloadProgress;
        try
        {
            if (Store.Error is { } error) throw new InvalidDataException(error);
            shortcuts?.Configure(Settings);
            Status = Settings.Enabled ? ModelReady ? "Ready" : "Prepare a local model before dictating" : "Dictation is off";
        }
        catch (Exception exception) { Phase = DictationPhase.Error; Status = exception.Message; }
    }

    private void AttachDesktop(DictationShortcuts shortcuts, DictationIndicatorWindow indicator)
    {
        shortcuts.Pressed += () => _ = ToggleAsync();
        shortcuts.Released += () => { if (Phase == DictationPhase.Listening) Stop(); else if (Phase == DictationPhase.Preparing) Cancel(); };
        shortcuts.Cancelled += () => Cancel();
        indicator.Finished += Stop; indicator.Cancelled += () => { if (IsBusy) Cancel(); else indicator?.Hide(); };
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
                    indicator?.Present(Settings, IsListening ? "Listening" : Phase == DictationPhase.Preparing ? "Preparing" : "Processing",
                        Status, IsListening, true, capture?.DurationSeconds ?? 0, capture?.Level ?? 0);
                    Changed?.Invoke(this, EventArgs.Empty);
                }
            }
        };
    }

    public void SaveSettings(DictationSettings value)
    {
        if (value.ValidationError() is { } problem) throw new InvalidDataException(problem);
        if (IsBusy) throw new InvalidOperationException("Finish or cancel dictation before changing settings.");
        var previous = Settings;
        shortcuts?.Configure(value);
        try { Store.Save(value); }
        catch { shortcuts?.Configure(previous); throw; }
        Status = value.Enabled ? ModelReady ? "Ready" : "Prepare a local model before dictating" : "Dictation is off";
        Phase = DictationPhase.Idle; hideAt = DateTimeOffset.MinValue;
        Changed?.Invoke(this, EventArgs.Empty);
    }

    public void CaptureShortcut(bool value) => shortcuts?.Suspend(value);

    public void PreviewPosition()
    {
        if (IsBusy) return;
        hideAt = DateTimeOffset.MaxValue;
        indicator?.Present(Settings, "Drag to position", "Drag this header anywhere. Your position is saved.", false, false, positionPreview: true);
    }

    public Task ToggleAsync()
    {
        if (disposed) return Task.CompletedTask;
        if (IsListening) { Stop(); return Task.CompletedTask; }
        if (IsBusy) { Cancel(); return Task.CompletedTask; }
        if (!Settings.Enabled) { ShowResult("Enable local dictation in Settings → Dictation.", error: true); return Task.CompletedTask; }
        if (Store.Error is { } error) { ShowResult(error, error: true); return Task.CompletedTask; }
        if (!ModelReady) { ShowResult("Prepare the selected local model in Settings → Dictation before speaking.", error: true); return Task.CompletedTask; }
        if (meetingBusy()) { ShowResult("Finish the meeting recording before using dictation.", error: true); return Task.CompletedTask; }
        return Begin(prepareOnly: false);
    }

    public Task PrepareModelAsync() => IsBusy || disposed ? Task.CompletedTask : Begin(prepareOnly: true);

    private Task Begin(bool prepareOnly)
    {
        cancellation = new CancellationTokenSource(); cancellationMessage = "Cancelled";
        activeSettings = Settings; finish = new(TaskCreationOptions.RunContinuationsAsynchronously);
        microphoneReleased = new(TaskCreationOptions.RunContinuationsAsynchronously);
        limitReached = meetingInterrupted = captureRequested = false;
        // Publish both the reservation and the hold-release state before any callback.
        Phase = DictationPhase.Preparing;
        var start = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var foreground = DictationTextTarget.ForegroundWindow();
        var current = operation = RunAsync(prepareOnly, start.Task, foreground, cancellation.Token);
        start.SetResult();
        Changed?.Invoke(this, EventArgs.Empty);
        return current;
    }

    private async Task RunAsync(bool prepareOnly, Task start, IntPtr foreground, CancellationToken token)
    {
        await start;
        var settings = activeSettings!;
        DictationAudio audio = default;
        IDisposable? cpu = null;
        var discardWorker = false;
        var previousText = LastText;
        string? completedText = null;
        try
        {
            token.ThrowIfCancellationRequested();
            var target = !prepareOnly && settings.Output == "insertAtCursor"
                ? await services.CaptureTarget(foreground, token) : null;
            token.ThrowIfCancellationRequested();
            SetPhase(DictationPhase.Preparing, prepareOnly ? "Preparing local model — microphone is off" : "Loading local model — microphone is off");
            await services.EnsureModel(settings.Model, token);
            token.ThrowIfCancellationRequested();
            if (prepareOnly) { ShowResult("Model downloaded and verified. Ready for local dictation."); return; }
            cpu = await models.CpuTranscription.EnterLiveAsync(token);
            var modelPath = models.ModelPath(settings.Model);
            if (worker is not null && worker.ModelKey != DictationSpeechWorker.Key(modelPath, settings.Language, settings.Threads))
            { var old = worker; worker = null; await old.DisposeAsync(); }
            worker ??= await services.CreateWorker(settings, token);
            token.ThrowIfCancellationRequested();
            if (settings.AudioCues) await PlayCueAsync(settings.StartSound, settings.CueVolume, token);
            token.ThrowIfCancellationRequested();
            captureRequested = true;
            capture = services.CreateCapture(settings.MaximumSamples);
            await capture.StartAsync(settings.MicrophoneId, token);
            listeningAt = Stopwatch.GetTimestamp();
            if (!meetingInterrupted) SetPhase(DictationPhase.Listening, settings.Activation == "hold" ? "Release the shortcut to transcribe" : "Press the shortcut again when finished");
            await finish!.Task.WaitAsync(token);
            SetPhase(DictationPhase.Processing, meetingInterrupted ? "Meeting started · finishing dictation for the clipboard"
                : limitReached ? "Limit reached · transcribing captured speech" : "Transcribing on this computer");
            audio = await capture.FinishAsync();
            await capture.DisposeAsync(); capture = null;
            // The meeting may open its microphone now; inference keeps its own audio/CPU lease.
            microphoneReleased!.TrySetResult();
            token.ThrowIfCancellationRequested();
            if (settings.AudioCues && !meetingInterrupted) await PlayCueAsync(settings.StopSound, settings.CueVolume, token);
            if (audio.DurationSeconds < 0.15 || !audio.HasSignal) { ShowResult("No speech captured. Clipboard unchanged."); return; }
            var text = await worker.TranscribeAsync(audio, token);
            token.ThrowIfCancellationRequested();
            if (string.IsNullOrWhiteSpace(text)) { ShowResult("No speech recognized. Clipboard unchanged."); return; }
            // Keep one recovery copy in RAM before clipboard access, which can fail or be
            // overwritten by the call application. It is never written to history.
            LastText = completedText = text;
            Changed?.Invoke(this, EventArgs.Empty);
            var delivered = await services.Deliver(text, settings.Output == "insertAtCursor" && !meetingInterrupted,
                target, token, () => !meetingInterrupted && !meetingBusy());
            token.ThrowIfCancellationRequested();
            ShowResult(delivered + (meetingInterrupted ? " · dictation finished for the meeting" : "") + (limitReached ? " · duration or buffer limit reached" : ""));
        }
        catch (OperationCanceledException)
        {
            if (completedText is not null) LastText = previousText;
            discardWorker = true; ShowResult(cancellationMessage);
        }
        catch (Exception exception)
        {
            discardWorker = true;
            if (token.IsCancellationRequested && completedText is not null) LastText = previousText;
            ShowResult(token.IsCancellationRequested ? cancellationMessage
                : completedText is not null ? "Could not deliver text. Use Copy last dictation to retry. " + exception.Message
                : exception.Message, error: !token.IsCancellationRequested);
        }
        finally
        {
            if (audio.Samples is not null) Array.Clear(audio.Samples);
            if (capture is not null)
            {
                try { await capture.DisposeAsync(); }
                catch (Exception exception)
                {
                    microphoneReleased?.TrySetException(exception);
                    if (!disposed) ShowResult(exception.Message, error: true);
                }
                capture = null;
            }
            microphoneReleased?.TrySetResult();
            try
            {
                if (discardWorker && worker is not null) { var current = worker; worker = null; await current.DisposeAsync(); }
            }
            finally
            {
                cpu?.Dispose();
                cancellation?.Dispose(); cancellation = null; finish = null; microphoneReleased = null; activeSettings = null; operation = null;
                Changed?.Invoke(this, EventArgs.Empty);
            }
        }
    }

    public void Stop() { if (IsListening) finish?.TrySetResult(); }

    private async Task PlayCueAsync(string sound, double volume, CancellationToken token)
    {
        using var current = CancellationTokenSource.CreateLinkedTokenSource(token);
        cueCancellation = current;
        try { await services.PlayCue(sound, volume, current.Token); }
        catch (OperationCanceledException) when (meetingInterrupted && !token.IsCancellationRequested)
        { /* Stop the cue for the meeting, retaining the recognition operation. */ }
        finally { if (ReferenceEquals(cueCancellation, current)) cueCancellation = null; }
    }

    public void Cancel(string message = "Cancelled")
    {
        if (!IsBusy) { indicator?.Hide(); return; }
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
            var elapsed = Stopwatch.GetElapsedTime(listeningAt).TotalSeconds;
            if (capture.IsFull || elapsed >= activeSettings!.MaxDurationSeconds) { limitReached = true; Stop(); }
            indicator?.Present(Settings, "Listening", Status, true, true, elapsed, capture.Level);
        }
        if (!IsBusy && DateTimeOffset.UtcNow >= hideAt) { indicator?.Hide(); hideAt = DateTimeOffset.MaxValue; }
    }

    private void SetPhase(DictationPhase phase, string message)
    {
        Phase = phase; Status = message; hideAt = DateTimeOffset.MaxValue;
        if (!disposed) indicator?.Present(Settings, phase switch { DictationPhase.Preparing => "Preparing", DictationPhase.Listening => "Listening", _ => "Processing" }, message, phase == DictationPhase.Listening, true);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void ShowResult(string message, bool error = false)
    {
        Phase = error ? DictationPhase.Error : DictationPhase.Result; Status = message;
        hideAt = DateTimeOffset.UtcNow.AddSeconds(error ? Math.Max(8, Settings.ResultDisplaySeconds) : Settings.ResultDisplaySeconds);
        if (!disposed && (error || Settings.ResultDisplaySeconds > 0)) indicator?.Present(Settings, error ? "Dictation needs attention" : "Dictation", message, false, false);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Await only microphone release, never the retained transcription or CPU lease.</summary>
    public Task BeforeMeetingCaptureAsync(CancellationToken token = default)
    {
        var released = dispatcher.CheckAccess()
            ? InterruptForMeeting()
            : dispatcher.InvokeAsync(InterruptForMeeting).Task.Unwrap();
        return released.WaitAsync(token);
    }

    private Task InterruptForMeeting()
    {
        if (!IsBusy) return Task.CompletedTask;
        meetingInterrupted = true;
        cueCancellation?.Cancel();
        if (!captureRequested)
        {
            // No capture startup can begin after this cancellation: RunAsync checks
            // its token immediately before assigning/opening the device.
            Cancel("Meeting started · dictation preparation stopped");
            microphoneReleased?.TrySetResult();
        }
        else
        {
            // RunAsync alone owns startup, drain, sample transfer and disposal. In
            // particular, a pending StartAsync must settle before handoff is acknowledged.
            finish?.TrySetResult();
            // A result may already be visible while worker cleanup is still awaited.
            // Preserve its terminal state and dismissal timer through that cleanup.
            if (Phase is not (DictationPhase.Result or DictationPhase.Error))
                SetPhase(DictationPhase.Processing, "Meeting started · finishing dictation for the clipboard");
        }
        return microphoneReleased?.Task ?? Task.CompletedTask;
    }

    public async Task CopyLastAsync()
    {
        if (LastText is not { } text || disposed) return;
        try
        {
            await services.Deliver(text, false, null, CancellationToken.None, () => false);
            ReportCopy("Last dictation copied to clipboard");
        }
        catch (Exception exception) { ReportCopy("Could not copy last dictation: " + exception.Message, error: true); }
    }

    private void ReportCopy(string message, bool error = false)
    {
        // Copying an older result must not take a live capture out of Listening.
        if (!IsBusy) ShowResult(message, error);
        else { Status = message; Changed?.Invoke(this, EventArgs.Empty); }
    }

    private void DetachMeetingHandoff()
    {
        if (runtime is not null && runtime.BeforeMeetingCapture == BeforeMeetingCaptureAsync)
            runtime.BeforeMeetingCapture = null;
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
        DetachMeetingHandoff(); models.Progress -= OnDownloadProgress;
        Cancel(); shortcuts?.Dispose(); indicator?.Close();
        if (operation is { } active) await active;
        if (worker is not null) { var old = worker; worker = null; await old.DisposeAsync(); }
    }

    /// <summary>The dispatcher cannot be awaited once Windows has begun closing the application.</summary>
    public void AbortForExit()
    {
        if (disposed) return;
        disposed = true; clock.Stop(); idleClock.Stop();
        DetachMeetingHandoff(); models.Progress -= OnDownloadProgress;
        cancellation?.Cancel(); worker?.Cancel(); shortcuts?.Dispose(); indicator?.Close();
        if (capture is { } current) _ = current.DisposeAsync();
    }
}
