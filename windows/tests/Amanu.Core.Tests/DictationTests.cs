using Amanu.Core.Dictation;

namespace Amanu.Core.Tests;

public sealed class DictationTests
{
    [Fact]
    public void Buffer_preserves_first_speech_at_limit_and_rejects_later_audio()
    {
        var buffer = new DictationBuffer(4);
        Assert.Equal(3, buffer.Append([0.1f, 0.2f, 0.3f]));
        Assert.Equal(1, buffer.Append([0.4f, 0.5f, 0.6f]));
        Assert.True(buffer.IsFull);
        var audio = buffer.Take();
        Assert.Equal(4, audio.Count);
        Assert.Equal([0.1f, 0.2f, 0.3f, 0.4f], audio.Samples);
        Assert.Equal(0, buffer.Append([0.7f]));
    }

    [Fact]
    public void Buffer_sanitizes_device_samples_before_native_inference()
    {
        var buffer = new DictationBuffer(8);
        buffer.Append([float.NaN, float.PositiveInfinity, float.NegativeInfinity, 4f, -3f, 0.25f]);
        var audio = buffer.Take();
        Assert.Equal([0f, 0f, 0f, 1f, -1f, 0.25f], audio.Samples.Take(audio.Count));
        Assert.True(audio.HasSignal);
    }

    [Fact]
    public void Silence_is_not_sent_to_an_autoregressive_model()
    {
        var buffer = new DictationBuffer(10);
        buffer.Append([0f, 0f, float.NaN]);
        Assert.False(buffer.Take().HasSignal);
    }

    [Fact]
    public void Clear_stops_accepting_audio_and_releases_the_buffer()
    {
        var buffer = new DictationBuffer(4);
        buffer.Append([1f, 0.5f]); buffer.Clear();
        Assert.Equal(0, buffer.Append([1f]));
        var audio = buffer.Take();
        Assert.Empty(audio.Samples); Assert.Equal(0, audio.Count);
    }

    [Fact]
    public void Duration_or_memory_cap_wins_without_a_ring_buffer()
    {
        Assert.Equal(4_800_000, new DictationSettings().MaximumSamples);
        Assert.Equal(250_000, (new DictationSettings { MaxDurationSeconds = 300, MaxBufferMB = 1 }).MaximumSamples);
        Assert.Equal(80_000, (new DictationSettings { MaxDurationSeconds = 5, MaxBufferMB = 512 }).MaximumSamples);
    }

    [Theory]
    [InlineData(double.NaN)] [InlineData(double.PositiveInfinity)] [InlineData(double.NegativeInfinity)]
    [InlineData(-1)] [InlineData(0)] [InlineData(3601)]
    public void Duration_must_be_finite_and_bounded(double value) => Assert.NotNull((new DictationSettings { MaxDurationSeconds = value }).ValidationError());

    [Fact]
    public void Other_numeric_bounds_are_checked_before_allocation_or_placement()
    {
        Assert.NotNull((new DictationSettings { MaxBufferMB = double.NaN }).ValidationError());
        Assert.NotNull((new DictationSettings { ModelIdleSeconds = -1 }).ValidationError());
        Assert.NotNull((new DictationSettings { Threads = 0 }).ValidationError());
        Assert.NotNull((new DictationSettings { IndicatorOpacity = 0 }).ValidationError());
        Assert.NotNull((new DictationSettings { IndicatorScale = 10 }).ValidationError());
        Assert.NotNull((new DictationSettings { CustomX = 1.1 }).ValidationError());
        Assert.NotNull((new DictationSettings { CueVolume = double.PositiveInfinity }).ValidationError());
        Assert.NotNull((new DictationSettings { ResultDisplaySeconds = -1 }).ValidationError());
    }

    [Fact]
    public void Shortcuts_require_a_real_modified_key_and_cannot_collide()
    {
        Assert.False(new DictationShortcut(0x20, 0).IsValid);
        Assert.False(new DictationShortcut(0x20, 4).IsValid);
        Assert.False(new DictationShortcut(0x11, 2).IsValid);
        Assert.False(new DictationShortcut(0xA2, 2, "LeftCtrl").IsValid);
        Assert.NotNull((new DictationSettings { CancelShortcut = new() }).ValidationError());
        Assert.Null(new DictationSettings().ValidationError());
        Assert.False(new DictationSettings().Enabled);
    }

    [Theory]
    [InlineData("cloud")] [InlineData("assemblyai")] [InlineData("../model")]
    public void Only_local_catalog_models_are_accepted(string model) => Assert.NotNull((new DictationSettings { Model = model }).ValidationError());

    [Fact]
    public void Placement_handles_negative_monitor_coordinates_and_oversized_panels()
    {
        var bottomRight = DictationPlacement.Within(-1920, -200, 1920, 1080, 360, 116, new DictationSettings { IndicatorPosition = "bottom-right", IndicatorMargin = 24 });
        Assert.Equal(-384, bottomRight.X); Assert.Equal(740, bottomRight.Y);
        var oversized = DictationPlacement.Within(-100, 30, 200, 100, 500, 300, new DictationSettings());
        Assert.Equal(-100, oversized.X); Assert.Equal(30, oversized.Y);
    }

    [Fact]
    public void Custom_positions_are_relative_to_available_display_space()
    {
        var position = DictationPlacement.Within(1000, 0, 1000, 500, 200, 100,
            new DictationSettings { IndicatorPosition = "custom", CustomX = 0.25, CustomY = 0.75 });
        Assert.Equal(1200, position.X); Assert.Equal(300, position.Y);
    }

    [Fact]
    public void Settings_round_trip_without_audio_or_derived_fields()
    {
        using var temporary = new TemporaryDirectory();
        var path = Path.Combine(temporary.Path, "dictation.json");
        var settings = new DictationSettings { Enabled = true, Activation = "hold", Output = "insertAtCursor", IndicatorPosition = "custom", CustomX = 0.2, Monitor = "DISPLAY2" };
        var store = new DictationSettingsStore(path); store.Load(); store.Save(settings);
        var restored = new DictationSettingsStore(path); restored.Load();
        Assert.Equal(settings, restored.Current); Assert.Null(restored.Error);
        Assert.DoesNotContain("maximum_samples", File.ReadAllText(path), StringComparison.Ordinal);
        Assert.Single(Directory.GetFiles(temporary.Path));
    }

    [Fact]
    public void Malformed_settings_are_preserved_and_do_not_enable_the_microphone()
    {
        using var temporary = new TemporaryDirectory();
        var path = Path.Combine(temporary.Path, "dictation.json");
        const string malformed = "{\"enabled\":true,\"max_duration_seconds\":-1}";
        File.WriteAllText(path, malformed);
        var store = new DictationSettingsStore(path); store.Load();
        Assert.NotNull(store.Error); Assert.False(store.Current.Enabled);
        Assert.Throws<InvalidDataException>(() => store.Save(new()));
        Assert.Equal(malformed, File.ReadAllText(path));
    }
}
