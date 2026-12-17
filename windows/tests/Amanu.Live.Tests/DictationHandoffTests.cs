using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Windows.Threading;
using Amanu.App;
using Amanu.Core.Dictation;
using Amanu.Core.Recording;
using Amanu.Core.Sessions;
using Xunit;

namespace Amanu.Live.Tests;

public sealed class DictationHandoffTests
{
    [Fact]
    public Task Immediate_hold_release_cancels_before_capture() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        var operation = fixture.Controller.ToggleAsync();
        Assert.True(fixture.Controller.IsBusy);
        Assert.Equal(DictationPhase.Preparing, fixture.Controller.Phase);
        fixture.Controller.Cancel();
        await operation;
        Assert.False(fixture.Capture.Starting.Task.IsCompleted);
        Assert.False(fixture.Controller.IsBusy);
    });

    [Fact]
    public Task Meeting_waits_for_microphone_release_but_not_dictation_inference() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.Capture.HoldDrain = true;
        var utterance = await fixture.Listen();
        var meeting = fixture.Meeting.StartManualAsync(DateTimeOffset.UtcNow);
        await fixture.Capture.Draining.Task;
        Assert.Equal(0, fixture.MeetingCapture.Starts);
        Assert.False(meeting.IsCompleted);
        fixture.Capture.Drain.SetResult();
        await meeting;
        await fixture.Worker.Decoding.Task;
        Assert.True(fixture.Capture.Disposed);
        Assert.Equal(1, fixture.MeetingCapture.Starts);
        Assert.False(utterance.IsCompleted);
        Assert.Equal(new[] { "soft" }, fixture.Cues); // No handoff stop cue.

        // The CPU gate may delay meeting live text, but must not delay its recording.
        var liveCpu = fixture.Models.CpuTranscription.EnterLiveAsync(CancellationToken.None);
        Assert.False(liveCpu.IsCompleted);
        await fixture.Controller.BeforeMeetingCaptureAsync();
        fixture.Worker.Result.SetResult("Finish this thought.");
        await utterance;
        using (await liveCpu) { }
        Assert.Equal("Finish this thought.", fixture.Controller.LastText);
        var delivery = Assert.Single(fixture.Deliveries);
        Assert.False(delivery.Insert);
        Assert.Equal("Finish this thought.", delivery.Text);
        Assert.Equal(1, fixture.Worker.DecodeCalls);
        Assert.Equal(1, fixture.Capture.Finishes);
        Assert.Equal(0, fixture.Worker.Cancellations);
        Assert.Equal(16_000, fixture.Worker.SampleCount);
        Assert.All(fixture.Capture.Samples, sample => Assert.Equal(0, sample));
        Assert.False(fixture.Controller.IsBusy); // There is no automatic resume.
    });

    [Fact]
    public Task Handoff_during_device_startup_waits_then_transcribes_exactly_once() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.Capture.HoldStart = true;
        var utterance = fixture.Controller.ToggleAsync();
        await fixture.Capture.Starting.Task;
        Assert.Equal(DictationPhase.Preparing, fixture.Controller.Phase);
        var meeting = fixture.Meeting.StartManualAsync(DateTimeOffset.UtcNow);
        var repeatedHandoff = fixture.Controller.BeforeMeetingCaptureAsync();
        Assert.False(meeting.IsCompleted);
        Assert.False(repeatedHandoff.IsCompleted);
        Assert.Equal(0, fixture.Capture.Finishes);
        Assert.Equal(0, fixture.MeetingCapture.Starts);
        fixture.Capture.Start.SetResult();
        await meeting;
        await repeatedHandoff;
        await fixture.Worker.Decoding.Task;
        fixture.Worker.Result.SetResult("Speech during startup.");
        await utterance;
        Assert.Equal(1, fixture.Capture.Finishes);
        Assert.Equal(1, fixture.Worker.DecodeCalls);
        Assert.False(Assert.Single(fixture.Deliveries).Insert);
    });

    [Fact]
    public Task Handoff_during_model_preparation_never_opens_the_microphone() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.HoldPreparation = true;
        var utterance = fixture.Controller.ToggleAsync();
        await fixture.Preparing.Task;
        await fixture.Meeting.StartManualAsync(DateTimeOffset.UtcNow);
        fixture.Prepare.SetResult();
        await utterance;
        Assert.Equal(0, fixture.CaptureCreations);
        Assert.Equal(0, fixture.WorkerCreations);
        Assert.Empty(fixture.Cues);
        Assert.Empty(fixture.Deliveries);
        Assert.Null(fixture.Controller.LastText);
    });

    [Fact]
    public Task Handoff_keeps_an_existing_decode_alive_and_changes_its_output_to_clipboard() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        var utterance = await fixture.Listen();
        fixture.Controller.Stop();
        await fixture.Worker.Decoding.Task;
        await fixture.Controller.BeforeMeetingCaptureAsync();
        await fixture.Controller.BeforeMeetingCaptureAsync();
        Assert.Equal(0, fixture.Worker.Cancellations);
        fixture.Worker.Result.SetResult("Already processing.");
        await utterance;
        Assert.Equal(1, fixture.Worker.DecodeCalls);
        Assert.False(Assert.Single(fixture.Deliveries).Insert);
    });

    [Fact]
    public Task Handoff_stops_a_playing_stop_cue_without_cancelling_the_transcription() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.HoldStopCue = true;
        var utterance = await fixture.Listen();
        fixture.Controller.Stop();
        await fixture.StopCuePlaying.Task;
        await fixture.Controller.BeforeMeetingCaptureAsync();
        await fixture.StopCueCancelled.Task;
        await fixture.Worker.Decoding.Task;
        fixture.Worker.Result.SetResult("Kept after the cue stopped.");
        await utterance;
        Assert.Equal(0, fixture.Worker.Cancellations);
        Assert.False(Assert.Single(fixture.Deliveries).Insert);
    });

    [Fact]
    public Task Explicit_cancel_still_discards_a_retained_utterance() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        var utterance = await fixture.Listen();
        await fixture.Controller.BeforeMeetingCaptureAsync();
        await fixture.Worker.Decoding.Task;
        fixture.Controller.Cancel();
        await utterance;
        fixture.Worker.Result.TrySetResult("A stale reply must not be delivered.");
        Assert.Null(fixture.Controller.LastText);
        Assert.Empty(fixture.Deliveries);
        Assert.Equal(1, fixture.Worker.Cancellations);
        Assert.True(fixture.Worker.Disposed);
        Assert.All(fixture.Capture.Samples, sample => Assert.Equal(0, sample));
    });

    [Fact]
    public Task A_handoff_during_delivery_invalidates_the_final_insertion_guard() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.HoldDelivery = true;
        var utterance = await fixture.Listen();
        fixture.Controller.Stop();
        fixture.Worker.Result.SetResult("Copy this instead.");
        await fixture.Delivering.Task;
        Assert.Equal("Copy this instead.", fixture.Controller.LastText);
        Assert.True(fixture.RequestedInsertion);
        await fixture.Controller.BeforeMeetingCaptureAsync();
        fixture.Deliver.SetResult();
        await utterance;
        Assert.False(Assert.Single(fixture.Deliveries).Insert);
    });

    [Fact]
    public Task Clipboard_failure_keeps_a_recoverable_transcript_and_copy_last_can_retry() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.FailDelivery = true;
        fixture.Worker.HoldDispose = true;
        var utterance = await fixture.Listen();
        await fixture.Controller.BeforeMeetingCaptureAsync();
        fixture.Worker.Result.SetResult("Recover this after the call.");
        await fixture.Worker.Disposing.Task;
        Assert.True(fixture.Controller.IsBusy);
        Assert.Equal(DictationPhase.Error, fixture.Controller.Phase);
        await fixture.Controller.BeforeMeetingCaptureAsync();
        Assert.Equal(DictationPhase.Error, fixture.Controller.Phase);
        fixture.Worker.Disposal.SetResult();
        await utterance;
        Assert.Equal(DictationPhase.Error, fixture.Controller.Phase);
        Assert.Equal("Recover this after the call.", fixture.Controller.LastText);
        Assert.Contains("Copy last dictation", fixture.Controller.Status);
        Assert.Empty(fixture.Deliveries);
        fixture.FailDelivery = false;
        await fixture.Controller.CopyLastAsync();
        Assert.Equal("Recover this after the call.", Assert.Single(fixture.Deliveries).Text);
        Assert.False(fixture.Deliveries[0].Insert);
        Assert.Equal(DictationPhase.Result, fixture.Controller.Phase);
    });

    [Fact]
    public Task Cancel_during_delivery_discards_the_current_recovery_text() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.HoldDelivery = true;
        var utterance = await fixture.Listen();
        fixture.Controller.Stop();
        fixture.Worker.Result.SetResult("Cancel this result.");
        await fixture.Delivering.Task;
        fixture.Controller.Cancel();
        await utterance;
        Assert.Null(fixture.Controller.LastText);
        Assert.Empty(fixture.Deliveries);
    });

    [Fact]
    public Task A_finished_utterance_cannot_restart_during_pending_meeting_capture_start() => OnDispatcher(async () =>
    {
        await using var fixture = new Fixture();
        fixture.MeetingCapture.HoldStart = true;
        var utterance = await fixture.Listen();
        var meeting = fixture.Meeting.StartManualAsync(DateTimeOffset.UtcNow);
        await fixture.MeetingCapture.Starting.Task;
        fixture.Worker.Result.SetResult("Completed before meeting startup.");
        await utterance;
        Assert.True(fixture.Meeting.IsStarting);
        Assert.False(fixture.Meeting.State.IsRecording);
        await fixture.Controller.ToggleAsync();
        Assert.Equal(1, fixture.CaptureCreations);
        Assert.False(fixture.Controller.IsBusy);
        fixture.MeetingCapture.Start.SetResult();
        await meeting;
    });

    private static TaskCompletionSource Signal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private static Task OnDispatcher(Func<Task> test)
    {
        var done = Signal();
        var thread = new Thread(() =>
        {
            var dispatcher = Dispatcher.CurrentDispatcher;
            SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(dispatcher));
            dispatcher.InvokeAsync(async () =>
            {
                try { await test(); done.TrySetResult(); }
                catch (Exception exception) { done.TrySetException(exception); }
                finally { dispatcher.BeginInvokeShutdown(DispatcherPriority.Send); }
            });
            Dispatcher.Run();
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return done.Task.WaitAsync(TimeSpan.FromSeconds(20));
    }

    private sealed class Fixture : IAsyncDisposable
    {
        private readonly string directory = Path.Combine(Path.GetTempPath(), "amanu-handoff-" + Guid.NewGuid());
        private readonly HttpClient http = new();
        public ModelManager Models { get; }
        public DictationController Controller { get; }
        public RecordingCoordinator Meeting { get; }
        public MeetingCapture MeetingCapture { get; } = new();
        public Capture Capture { get; } = new();
        public Decoder Worker { get; }
        public int CaptureCreations, WorkerCreations;
        public bool HoldPreparation, HoldDelivery, FailDelivery, HoldStopCue, RequestedInsertion;
        public readonly TaskCompletionSource Preparing = Signal(), Prepare = Signal();
        public readonly TaskCompletionSource Delivering = Signal(), Deliver = Signal();
        public readonly TaskCompletionSource StopCuePlaying = Signal(), StopCueCancelled = Signal();
        public List<string> Cues { get; } = [];
        public List<(string Text, bool Insert)> Deliveries { get; } = [];

        public Fixture()
        {
            Models = new ModelManager(directory, http, directory);
            Directory.CreateDirectory(Models.LiveRuntimeDirectory);
            Directory.CreateDirectory(Models.ModelDirectory);
            File.WriteAllText(Path.Combine(Models.LiveRuntimeDirectory, "transcribe.dll"), "test");
            File.WriteAllText(Models.ModelPath("whisper"), "test");
            var settings = new DictationSettings { Enabled = true, Output = "insertAtCursor", ResultDisplaySeconds = 0 };
            var store = new DictationSettingsStore(Path.Combine(directory, "dictation.json"));
            store.Save(settings);
            Worker = new Decoder(DictationSpeechWorker.Key(Models.ModelPath("whisper"), settings.Language, settings.Threads));
            Meeting = new RecordingCoordinator(new SessionStore(Path.Combine(directory, "meetings"), Environment.ProcessId),
                new AutoRecordPolicy(new AutoRecordOptions(true, TimeSpan.Zero, TimeSpan.Zero, TimeSpan.Zero,
                    TimeSpan.FromMinutes(10), TimeSpan.FromHours(5))), MeetingCapture);
            var services = new DictationServices(Models)
            {
                EnsureModel = async (_, token) => { Preparing.TrySetResult(); if (HoldPreparation) await Prepare.Task.WaitAsync(token); },
                CreateCapture = _ => { CaptureCreations++; return Capture; },
                CreateWorker = (_, _) => { WorkerCreations++; return Task.FromResult<IDictationSpeechWorker>(Worker); },
                CaptureTarget = (_, _) => Task.FromResult<DictationTextTarget?>(null),
                PlayCue = async (sound, _, token) =>
                {
                    Cues.Add(sound);
                    if (sound != "bright" || !HoldStopCue) return;
                    StopCuePlaying.TrySetResult();
                    try { await Task.Delay(Timeout.Infinite, token); }
                    finally { StopCueCancelled.TrySetResult(); }
                },
                Deliver = async (text, insert, _, token, mayInsert) =>
                {
                    RequestedInsertion = insert;
                    Delivering.TrySetResult();
                    if (HoldDelivery) await Deliver.Task.WaitAsync(token);
                    if (FailDelivery) throw new ExternalException("Clipboard busy");
                    var pasted = insert && mayInsert();
                    Deliveries.Add((text, pasted));
                    return pasted ? "Paste sent" : "Copied to clipboard";
                },
            };
            Controller = new DictationController(directory, Models, Dispatcher.CurrentDispatcher,
                () => Meeting.IsStarting || Meeting.State.IsRecording, services);
            Meeting.BeforeCaptureStart = Controller.BeforeMeetingCaptureAsync;
        }

        public async Task<Task> Listen()
        {
            var listening = Signal();
            void Changed(object? sender, EventArgs args) { if (Controller.IsListening) listening.TrySetResult(); }
            Controller.Changed += Changed;
            var operation = Controller.ToggleAsync();
            try { await listening.Task.WaitAsync(TimeSpan.FromSeconds(3)); }
            finally { Controller.Changed -= Changed; }
            return operation;
        }

        public async ValueTask DisposeAsync()
        {
            Prepare.TrySetResult(); Deliver.TrySetResult(); Capture.Start.TrySetResult(); Capture.Drain.TrySetResult();
            Worker.Result.TrySetResult(""); MeetingCapture.Start.TrySetResult();
            Worker.Disposal.TrySetResult();
            await Controller.DisposeAsync();
            await Meeting.DisposeAsync();
            http.Dispose();
            Directory.Delete(directory, recursive: true);
        }
    }

    private sealed class Capture : IDictationAudioCapture
    {
        public bool HoldStart, HoldDrain, Disposed;
        public int Finishes;
        public float[] Samples { get; } = Enumerable.Repeat(0.25f, 16_000).ToArray();
        public readonly TaskCompletionSource Starting = Signal(), Start = Signal();
        public readonly TaskCompletionSource Draining = Signal(), Drain = Signal();
        public bool IsFull => false;
        public double DurationSeconds => 1;
        public float Level => 0.25f;
        public double SecondsSincePacket => 0;
        public Exception? Error => null;
        public async Task StartAsync(string? microphoneId, CancellationToken token)
        {
            Starting.TrySetResult();
            if (HoldStart) await Start.Task.WaitAsync(token);
        }
        public async Task<DictationAudio> FinishAsync()
        {
            Finishes++; Draining.TrySetResult();
            if (HoldDrain) await Drain.Task;
            return new DictationAudio(Samples, Samples.Length);
        }
        public ValueTask DisposeAsync() { Disposed = true; return ValueTask.CompletedTask; }
    }

    private sealed class Decoder(string key) : IDictationSpeechWorker
    {
        public string ModelKey => key;
        public DateTimeOffset LastUsed => DateTimeOffset.UtcNow;
        public int DecodeCalls, Cancellations, SampleCount;
        public bool Disposed, HoldDispose;
        public readonly TaskCompletionSource Disposing = Signal(), Disposal = Signal();
        public TaskCompletionSource Decoding { get; } = Signal();
        public TaskCompletionSource<string> Result { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public async Task<string> TranscribeAsync(DictationAudio audio, CancellationToken token)
        {
            DecodeCalls++; SampleCount = audio.Count;
            Assert.All(audio.Samples.AsSpan(0, audio.Count).ToArray(), sample => Assert.Equal(0.25f, sample));
            Decoding.TrySetResult();
            return await Result.Task.WaitAsync(token);
        }
        public void Cancel() => Cancellations++;
        public async ValueTask DisposeAsync()
        {
            Disposed = true; Disposing.TrySetResult();
            if (HoldDispose) await Disposal.Task;
        }
    }

    private sealed class MeetingCapture : IAudioCapture
    {
        public int Starts;
        public bool HoldStart;
        public readonly TaskCompletionSource Starting = Signal(), Start = Signal();
        public async Task StartAsync(SessionHandle session, string? processFamily, CancellationToken cancellationToken)
        {
            Starts++; Starting.TrySetResult();
            if (HoldStart) await Start.Task.WaitAsync(cancellationToken);
        }
        public Task<CaptureStopResult> StopAsync(CancellationToken cancellationToken) => Task.FromResult(new CaptureStopResult(0, 0));
        public Task SetPausedAsync(bool paused, CancellationToken cancellationToken) => Task.CompletedTask;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }
}
