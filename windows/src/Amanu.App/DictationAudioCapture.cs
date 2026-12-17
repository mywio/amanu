using System.Diagnostics;
using System.IO;
using Amanu.Core.Dictation;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace Amanu.App;

/// <summary>Microphone-only capture. PCM lives in a bounded RAM buffer and is never written to disk.</summary>
internal interface IDictationAudioCapture : IAsyncDisposable
{
    bool IsFull { get; }
    double DurationSeconds { get; }
    float Level { get; }
    double SecondsSincePacket { get; }
    Exception? Error { get; }
    Task StartAsync(string? microphoneId, CancellationToken token);
    Task<DictationAudio> FinishAsync();
}

internal sealed class DictationAudioCapture : IDictationAudioCapture
{
    private readonly DictationBuffer buffer;
    private readonly Lock lifecycle = new();
    private readonly TaskCompletionSource stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private Task? startup, shutdown;
    private WasapiRecorder? recorder;
    private MMDevice? device;
    private LiveAudioResampler? resampler;
    private int stopping;
    private bool started;
    private Exception? stopFailure;
    private long lastPacket = Stopwatch.GetTimestamp();
    private Exception? error;

    public DictationAudioCapture(int maximumSamples) => buffer = new(maximumSamples);
    public bool IsFull => buffer.IsFull;
    public double DurationSeconds => buffer.DurationSeconds;
    public float Level => buffer.Peak;
    public double SecondsSincePacket => Stopwatch.GetElapsedTime(Interlocked.Read(ref lastPacket)).TotalSeconds;
    public Exception? Error => Volatile.Read(ref error);

    public Task StartAsync(string? microphoneId, CancellationToken token)
    {
        lock (lifecycle)
        {
            if (startup is not null || shutdown is not null) throw new InvalidOperationException("Microphone capture has already started or closed.");
            return startup = StartDeviceAsync(microphoneId, token);
        }
    }

    private Task StartDeviceAsync(string? microphoneId, CancellationToken token) => Task.Run(async () =>
    {
        token.ThrowIfCancellationRequested();
        if (string.IsNullOrEmpty(microphoneId))
            recorder = await new WasapiRecorderBuilder().WithDefaultDeviceStreamRouting().BuildAsync().ConfigureAwait(false);
        else
        {
            using var devices = new MMDeviceEnumerator();
            device = devices.GetDevice(microphoneId);
            recorder = new WasapiRecorderBuilder().WithDevice(device).Build();
        }
        token.ThrowIfCancellationRequested();
        resampler = new LiveAudioResampler(recorder.WaveFormat);
        recorder.DataAvailable += OnData;
        recorder.RecordingStopped += (_, args) =>
        {
            if (args.Exception is not null) Volatile.Write(ref error, args.Exception);
            else if (Volatile.Read(ref stopping) == 0) Volatile.Write(ref error, new InvalidOperationException("The microphone stopped unexpectedly."));
            stopped.TrySetResult();
        };
        Interlocked.Exchange(ref lastPacket, Stopwatch.GetTimestamp());
        token.ThrowIfCancellationRequested();
        recorder.StartRecording();
        started = true;
    }, token);

    private void OnData(ReadOnlySpan<byte> bytes, AudioClientBufferFlags flags, long position, long timestamp)
    {
        if (Volatile.Read(ref stopping) != 0 || resampler is null) return;
        try
        {
            var samples = resampler.Convert(bytes, flags.HasFlag(AudioClientBufferFlags.Silent));
            try { buffer.Append(samples); }
            finally { Array.Clear(samples); }
            Interlocked.Exchange(ref lastPacket, Stopwatch.GetTimestamp());
        }
        catch (Exception exception) { Volatile.Write(ref error, exception); }
    }

    public async Task<DictationAudio> FinishAsync()
    {
        await StopDeviceAsync().ConfigureAwait(false);
        if (stopFailure is not null) throw new IOException("Could not stop dictation cleanly.", stopFailure);
        return buffer.Take();
    }

    private Task StopDeviceAsync()
    {
        // Every caller must await the same shutdown, including a concurrent app-exit
        // cleanup. Returning early here could clear the buffer while WASAPI drains.
        lock (lifecycle) return shutdown ??= StopDeviceCoreAsync(startup);
    }

    private async Task StopDeviceCoreAsync(Task? pendingStart)
    {
        Interlocked.Exchange(ref stopping, 1);
        if (pendingStart is not null)
        {
            try { await pendingStart.ConfigureAwait(false); }
            catch { /* Startup's caller receives its error; release any partially opened device. */ }
        }
        var current = recorder;
        recorder = null;
        if (current is null) { device?.Dispose(); device = null; return; }
        await Task.Run(async () =>
        {
            try
            {
                if (!started) return;
                try { current.StopRecording(); }
                catch (Exception exception)
                {
                    // Finish reports a failed drain. Disposal still releases the device for meetings.
                    stopFailure = exception;
                    return;
                }
                try { await stopped.Task.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); }
                catch (TimeoutException) { }
            }
            finally
            {
                current.DataAvailable -= OnData;
                try { await current.DisposeAsync().ConfigureAwait(false); }
                finally { device?.Dispose(); device = null; }
            }
        }).ConfigureAwait(false);
    }

    public async ValueTask DisposeAsync()
    {
        try { await StopDeviceAsync().ConfigureAwait(false); }
        finally { buffer.Clear(); }
    }
}
