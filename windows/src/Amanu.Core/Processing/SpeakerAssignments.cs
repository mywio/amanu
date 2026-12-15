using System.Text.Json;

namespace Amanu.Core.Processing;

public sealed record SpeakerAssignments(IReadOnlyDictionary<string, string> Names, IReadOnlyDictionary<string, string> Sources)
{
    public static SpeakerAssignments Empty => new(new Dictionary<string, string>(), new Dictionary<string, string>());

    public static SpeakerAssignments Parse(string text)
    {
        using var json = JsonDocument.Parse(text);
        var root = json.RootElement;
        var names = new Dictionary<string, string>(StringComparer.Ordinal);
        var sources = new Dictionary<string, string>(StringComparer.Ordinal);
        var whole = root.TryGetProperty("source", out var source) ? source.GetString() : null;
        if (root.TryGetProperty("names", out var list))
            foreach (var pair in list.EnumerateObject())
                if (pair.Value.GetString() is { Length: > 0 } name) names[pair.Name] = name;
        if (root.TryGetProperty("sources", out var each))
            foreach (var pair in each.EnumerateObject()) sources[pair.Name] = pair.Value.GetString() ?? "";
        foreach (var label in names.Keys) sources.TryAdd(label, whole ?? "model");
        return new(names, sources);
    }
}
