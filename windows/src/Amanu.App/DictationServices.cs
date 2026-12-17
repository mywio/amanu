using Amanu.Core.Dictation;

namespace Amanu.App;

/// <summary>Device and desktop boundaries, replaceable in controller lifecycle tests.</summary>
internal sealed class DictationServices(ModelManager models)
{
    public Func<string, CancellationToken, Task> EnsureModel { get; init; } = models.EnsureDictationReadyAsync;
    public Func<int, IDictationAudioCapture> CreateCapture { get; init; } = maximum => new DictationAudioCapture(maximum);
    public Func<DictationSettings, CancellationToken, Task<IDictationSpeechWorker>> CreateWorker { get; init; }
        = async (settings, token) => await DictationSpeechWorker.CreateAsync(models.LiveRuntimeDirectory,
            models.ModelPath(settings.Model), settings.Language, settings.Threads, token);
    public Func<IntPtr, CancellationToken, Task<DictationTextTarget?>> CaptureTarget { get; init; } = DictationTextTarget.CaptureAsync;
    public Func<string, bool, DictationTextTarget?, CancellationToken, Func<bool>, Task<string>> Deliver { get; init; }
        = DictationTextTarget.DeliverAsync;
    public Func<string, double, CancellationToken, Task> PlayCue { get; init; } = DictationCue.PlayAsync;
}
