namespace Amanu.Core.Dictation;

public readonly record struct DictationAudio(float[] Samples, int Count)
{
    public double DurationSeconds => (double)Count / DictationBuffer.SampleRate;
    public bool HasSignal => Samples.AsSpan(0, Count).ContainsAnyExcept(0f);
}

/// <summary>Preserves the beginning of an utterance; a full buffer stops capture instead of overwriting speech.</summary>
public sealed class DictationBuffer
{
    public const int SampleRate = 16_000;
    private readonly Lock gate = new();
    private float[] samples;
    private int count;
    private bool accepting = true;
    private float peak;

    public DictationBuffer(int maximumSamples)
    {
        ArgumentOutOfRangeException.ThrowIfLessThan(maximumSamples, 1);
        samples = new float[maximumSamples];
    }

    public bool IsFull { get { lock (gate) return count >= samples.Length; } }
    public double DurationSeconds { get { lock (gate) return (double)count / SampleRate; } }
    public float Peak { get { lock (gate) return peak; } }

    public int Append(ReadOnlySpan<float> packet)
    {
        lock (gate)
        {
            if (!accepting) return 0;
            var take = Math.Min(packet.Length, samples.Length - count);
            peak = 0;
            for (var index = 0; index < take; index++)
            {
                var value = float.IsFinite(packet[index]) ? Math.Clamp(packet[index], -1, 1) : 0;
                samples[count++] = value;
                peak = Math.Max(peak, Math.Abs(value));
            }
            return take;
        }
    }

    public DictationAudio Take()
    {
        lock (gate)
        {
            accepting = false;
            var result = new DictationAudio(samples, count);
            samples = [];
            count = 0;
            return result;
        }
    }

    public void Clear()
    {
        lock (gate)
        {
            accepting = false;
            Array.Clear(samples);
            samples = [];
            count = 0;
            peak = 0;
        }
    }
}

public readonly record struct DictationPlacement(double X, double Y)
{
    public static DictationPlacement Within(double left, double top, double width, double height,
        double panelWidth, double panelHeight, DictationSettings settings)
    {
        var horizontal = settings.IndicatorPosition switch
        {
            "custom" => settings.CustomX,
            "top-left" or "middle-left" or "bottom-left" => 0,
            "top-right" or "middle-right" or "bottom-right" => 1,
            _ => 0.5,
        };
        var vertical = settings.IndicatorPosition switch
        {
            "custom" => settings.CustomY,
            "top-left" or "top-center" or "top-right" => 0,
            "bottom-left" or "bottom-center" or "bottom-right" => 1,
            _ => 0.5,
        };
        var margin = settings.IndicatorPosition == "custom" ? 0 : settings.IndicatorMargin;
        var x = left + margin + Math.Max(0, width - panelWidth - 2 * margin) * horizontal;
        var y = top + margin + Math.Max(0, height - panelHeight - 2 * margin) * vertical;
        return new(Math.Clamp(x, left, left + Math.Max(0, width - panelWidth)),
            Math.Clamp(y, top, top + Math.Max(0, height - panelHeight)));
    }
}
