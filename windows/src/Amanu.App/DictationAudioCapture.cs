using System.Diagnostics;
using Amanu.Core.Dictation;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace Amanu.App;

/// <summary>Microphone-only capture. PCM lives in a bounded RAM buffer and is never written to disk.</summary>
internal sealed class DictationAudioCapture : IAsyncDisposable
{
    private readonly DictationBuffer buffer;
    private readonly TaskCompletionSource stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private WasapiRecorder? recorder;
    private MMDevice? device;
    private LiveAudioResampler? resampler;
    private int stopping;
    private long lastPacket = Stopwatch.GetTimestamp();
    private Exception? error;

    public DictationAudioCapture(int maximumSamples) => buffer = new(maximumSamples);
    public bool IsFull => buffer.IsFull;
    public double DurationSeconds => buffer.DurationSeconds;
    public float Level => buffer.Peak;
    public double SecondsSincePacket => Stopwatch.GetElapsedTime(Interlocked.Read(ref lastPacket)).TotalSeconds;
    public Exception? Error => Volatile.Read(ref error);

    public Task StartAsync(string? microphoneId, CancellationToken token) => Task.Run(async () =>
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
        recorder.StartRecording();
    }, token);

    private void OnData(ReadOnlySpan<byte> bytes, AudioClientBufferFlags flags, long position, long timestamp)
    {
        if (Volatile.Read(ref stopping) != 0 || resampler is null) return;
        try
        {
            var samples = resampler.Convert(bytes, flags.HasFlag(AudioClientBufferFlags.Silent));
            buffer.Append(samples);
            Array.Clear(samples);
            Interlocked.Exchange(ref lastPacket, Stopwatch.GetTimestamp());
        }
        catch (Exception exception) { Volatile.Write(ref error, exception); }
    }

    public async Task<DictationAudio> FinishAsync()
    {
        await StopDeviceAsync().ConfigureAwait(false);
        return buffer.Take();
    }

    private async Task StopDeviceAsync()
    {
        if (Interlocked.Exchange(ref stopping, 1) != 0) return;
        var current = recorder;
        recorder = null;
        if (current is null) { device?.Dispose(); device = null; return; }
        await Task.Run(async () =>
        {
            try
            {
                current.StopRecording();
                try { await stopped.Task.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); }
                catch (TimeoutException) { }
            }
            finally
            {
                current.DataAvailable -= OnData;
                await current.DisposeAsync().ConfigureAwait(false);
                device?.Dispose(); device = null;
            }
        }).ConfigureAwait(false);
    }

    public async ValueTask DisposeAsync()
    {
        try { await StopDeviceAsync().ConfigureAwait(false); }
        finally { buffer.Clear(); }
    }
}
