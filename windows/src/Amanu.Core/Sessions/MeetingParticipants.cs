using System.Text.Json;
using Amanu.Core.Processing;

namespace Amanu.Core.Sessions;

/// <summary>The same recording-level list of names that the macOS app reads.</summary>
public static class MeetingParticipants
{
    private const string FileName = "participants.json";
    private static readonly object Gate = new();

    public static IReadOnlyList<string> Read(string directory)
    {
        try
        {
            var names = JsonSerializer.Deserialize<string[]>(File.ReadAllText(Path.Combine(directory, FileName)));
            if (names is null || names.Any(name => name is null))
                throw new JsonException("Expected a list of participant names.");
            return names;
        }
        catch (FileNotFoundException)
        {
            // Before the participant list existed, a hand-entered name lived on its speaker label.
            try
            {
                var speakers = SpeakerAssignments.Parse(File.ReadAllText(Path.Combine(directory, "speakers.json")));
                return speakers.Names.OrderBy(pair => pair.Key, StringComparer.Ordinal)
                    .Where(pair => speakers.Sources[pair.Key] == "manual")
                    .Select(pair => pair.Value.Trim()).Where(name => name.Length > 0)
                    .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return []; }
        }
    }

    public static IReadOnlyList<string> Add(string directory, string input)
    {
        var name = input.Trim();
        return Update(directory, names =>
        {
            if (name.Length == 0 || names.Contains(name, StringComparer.OrdinalIgnoreCase)) return false;
            names.Add(name);
            return true;
        });
    }

    public static IReadOnlyList<string> Remove(string directory, string name) =>
        Update(directory, names => names.Remove(name));

    private static IReadOnlyList<string> Update(string directory, Func<List<string>, bool> edit)
    {
        lock (Gate)
        {
            var names = Read(directory).ToList();
            if (edit(names)) SessionStore.WriteJsonAtomically(Path.Combine(directory, FileName), names);
            return names;
        }
    }
}
