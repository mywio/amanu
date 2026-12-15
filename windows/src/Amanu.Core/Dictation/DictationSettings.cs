using System.Text.Json;
using System.Text.Json.Serialization;

namespace Amanu.Core.Dictation;

/// <summary>Dictation is independent of the meeting pipeline and can only select a local model.</summary>
public sealed record DictationShortcut(int Key = 0x20, uint Modifiers = 3, string Label = "Space")
{
    [JsonIgnore] public bool IsValid => Key is > 0 and <= 0xFE && Modifiers is > 0 and <= 15
        && !string.IsNullOrWhiteSpace(Label) && Label.Length <= 40
        && (Modifiers & 0xB) != 0 && Key is not (0x10 or 0x11 or 0x12 or 0x5B or 0x5C or >= 0xA0 and <= 0xA5);
    [JsonIgnore] public string Display => string.Join("+", new[]
    {
        (Modifiers & 2) != 0 ? "Ctrl" : null, (Modifiers & 1) != 0 ? "Alt" : null,
        (Modifiers & 4) != 0 ? "Shift" : null, (Modifiers & 8) != 0 ? "Win" : null, Label,
    }.Where(item => item is not null));
}

public sealed record DictationSettings
{
    public bool Enabled { get; init; }
    public string Model { get; init; } = "whisper";
    public string Language { get; init; } = "auto";
    public string? MicrophoneId { get; init; }
    public DictationShortcut Shortcut { get; init; } = new();
    public DictationShortcut CancelShortcut { get; init; } = new(0x1B, 3, "Escape");
    public string Activation { get; init; } = "toggle";
    public string Output { get; init; } = "clipboard";
    public double MaxDurationSeconds { get; init; } = 300;
    public double MaxBufferMB { get; init; } = 64;
    public double ModelIdleSeconds { get; init; } = 120;
    public int Threads { get; init; } = Math.Clamp(Environment.ProcessorCount / 2, 1, 8);
    public string IndicatorPosition { get; init; } = "top-center";
    public string? Monitor { get; init; }
    public double CustomX { get; init; } = 0.5;
    public double CustomY { get; init; } = 0.1;
    public double IndicatorOpacity { get; init; } = 0.95;
    public double IndicatorScale { get; init; } = 1;
    public double IndicatorMargin { get; init; } = 24;
    public bool ShowTimer { get; init; } = true;
    public bool ShowLevelMeter { get; init; } = true;
    public bool AudioCues { get; init; } = true;
    public double CueVolume { get; init; } = 0.3;
    public string StartSound { get; init; } = "soft";
    public string StopSound { get; init; } = "bright";
    public double ResultDisplaySeconds { get; init; } = 3;

    public static readonly string[] Models = ["whisper", "parakeet", "gigaam"];
    public static readonly string[] Positions = ["top-left", "top-center", "top-right", "middle-left", "center", "middle-right", "bottom-left", "bottom-center", "bottom-right", "custom"];
    public static readonly string[] Sounds = ["soft", "bright", "none"];

    public string? ValidationError()
    {
        if (!Models.Contains(Model)) return "Choose a supported local speech model.";
        if (Shortcut is null || !Shortcut.IsValid || CancelShortcut is null || !CancelShortcut.IsValid)
            return "Use a key with Ctrl, Alt, or Win for each shortcut.";
        if (Shortcut.Key == CancelShortcut.Key && Shortcut.Modifiers == CancelShortcut.Modifiers)
            return "Start/stop and cancel must use different shortcuts.";
        if (Activation is not ("toggle" or "hold")) return "Choose Toggle or Hold to talk.";
        if (Output is not ("clipboard" or "insertAtCursor")) return "Choose clipboard or insertion output.";
        if (!InRange(MaxDurationSeconds, 5, 3600)) return "Maximum duration must be between 5 and 3600 seconds.";
        if (!InRange(MaxBufferMB, 1, 512)) return "Audio buffer must be between 1 and 512 MB.";
        if (!InRange(ModelIdleSeconds, 0, 3600)) return "Model idle time must be between 0 and 3600 seconds.";
        if (Threads is < 1 or > 64) return "CPU threads must be between 1 and 64.";
        if (!Positions.Contains(IndicatorPosition)) return "Choose an indicator position.";
        if (!InRange(CustomX, 0, 1) || !InRange(CustomY, 0, 1)) return "Custom position must be inside the selected display.";
        if (!InRange(IndicatorOpacity, 0.25, 1)) return "Indicator opacity must be between 25% and 100%.";
        if (!InRange(IndicatorScale, 0.75, 2)) return "Indicator scale must be between 75% and 200%.";
        if (!InRange(IndicatorMargin, 0, 200)) return "Indicator margin must be between 0 and 200 pixels.";
        if (!InRange(CueVolume, 0, 1)) return "Sound volume must be between 0% and 100%.";
        if (!Sounds.Contains(StartSound) || !Sounds.Contains(StopSound)) return "Choose a supported recording sound.";
        if (!InRange(ResultDisplaySeconds, 0, 60)) return "Result display time must be between 0 and 60 seconds.";
        if (Language is null || Language.Length > 12 || Language.Any(character => !char.IsAsciiLetter(character) && character != '-'))
            return "Use auto or a language code such as en, de, or fr.";
        return null;
    }

    private static bool InRange(double value, double minimum, double maximum) => double.IsFinite(value) && value >= minimum && value <= maximum;

    [JsonIgnore] public int MaximumSamples => checked((int)Math.Min(MaxDurationSeconds * DictationBuffer.SampleRate, MaxBufferMB * 1_000_000 / sizeof(float)));
}

/// <summary>A separate file makes dictation usable even when meeting transcription is disabled.</summary>
public sealed class DictationSettingsStore(string path)
{
    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        PropertyNameCaseInsensitive = true,
        WriteIndented = true,
    };
    public string Path { get; } = path;
    public DictationSettings Current { get; private set; } = new();
    public string? Error { get; private set; }
    public event EventHandler? Changed;

    public void Load()
    {
        try
        {
            if (!File.Exists(Path)) { Current = new(); Error = null; return; }
            var candidate = JsonSerializer.Deserialize<DictationSettings>(File.ReadAllText(Path), Json)
                ?? throw new InvalidDataException("Dictation settings must contain an object.");
            if (candidate.ValidationError() is { } problem) throw new InvalidDataException(problem);
            Current = candidate;
            Error = null;
        }
        catch (Exception exception) when (exception is IOException or InvalidDataException or JsonException or UnauthorizedAccessException)
        {
            Error = exception.Message;
        }
    }

    public void Save(DictationSettings settings)
    {
        if (Error is not null) throw new InvalidDataException("Fix or remove the unreadable dictation.json file before changing its settings: " + Error);
        if (settings.ValidationError() is { } problem) throw new InvalidDataException(problem);
        Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
        var temporary = Path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(temporary, JsonSerializer.Serialize(settings, Json));
            File.Move(temporary, Path, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
        Current = settings;
        Changed?.Invoke(this, EventArgs.Empty);
    }
}
