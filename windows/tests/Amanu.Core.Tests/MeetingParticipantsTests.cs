using System.Text.Json;
using Amanu.Core.Sessions;

namespace Amanu.Core.Tests;

public sealed class MeetingParticipantsTests
{
    [Theory]
    [InlineData("{")]
    [InlineData("null")]
    [InlineData("""{"names":null,"sources":42,"source":[]}""")]
    [InlineData("""{"names":{"me":false},"sources":{"me":[]}}""")]
    public void Broken_legacy_labels_do_not_block_manual_entry(string json)
    {
        using var meeting = new TemporaryDirectory();
        File.WriteAllText(Path.Combine(meeting.Path, "speakers.json"), json);
        Assert.Empty(MeetingParticipants.Read(meeting.Path));
        Assert.Equal(new[] { "Alex" }, MeetingParticipants.Add(meeting.Path, "Alex"));
    }

    [Fact]
    public void Multiple_people_can_be_added_without_a_transcript_or_invite()
    {
        using var meeting = new TemporaryDirectory();
        using var other = new TemporaryDirectory();
        Assert.Empty(MeetingParticipants.Read(meeting.Path));
        MeetingParticipants.Add(meeting.Path, "  María, Jr.  ");
        MeetingParticipants.Add(meeting.Path, "Busi");
        MeetingParticipants.Add(meeting.Path, "maría, jr.");
        MeetingParticipants.Add(meeting.Path, " ");
        Assert.Equal(new[] { "María, Jr.", "Busi" }, MeetingParticipants.Read(meeting.Path));
        Assert.Empty(MeetingParticipants.Read(other.Path));
        MeetingParticipants.Remove(meeting.Path, "María, Jr.");
        Assert.Equal(new[] { "Busi" }, MeetingParticipants.Read(meeting.Path));
    }

    [Theory]
    [InlineData("""{"names":{"them":"Alex","me":"Guessed"},"sources":{"them":"manual","me":"model"}}""")]
    [InlineData("""{"source":"manual","names":{"them":"Alex"}}""")]
    public void Existing_manual_names_can_be_kept_or_removed_independently_of_voice_labels(string speakers)
    {
        using var meeting = new TemporaryDirectory();
        var path = Path.Combine(meeting.Path, "speakers.json");
        File.WriteAllText(path, speakers);
        Assert.Equal(new[] { "Alex" }, MeetingParticipants.Read(meeting.Path));
        MeetingParticipants.Add(meeting.Path, "Busi");
        Assert.Equal(new[] { "Alex", "Busi" }, MeetingParticipants.Read(meeting.Path));
        MeetingParticipants.Remove(meeting.Path, "Busi");
        MeetingParticipants.Remove(meeting.Path, "Alex");
        Assert.Empty(MeetingParticipants.Read(meeting.Path));
        Assert.Equal(speakers, File.ReadAllText(path));
    }

    [Fact]
    public void A_failed_edit_preserves_an_unreadable_list()
    {
        using var meeting = new TemporaryDirectory();
        var path = Path.Combine(meeting.Path, "participants.json");
        File.WriteAllText(path, "{}");
        Assert.Throws<JsonException>(() => MeetingParticipants.Add(meeting.Path, "Alex"));
        Assert.Equal("{}", File.ReadAllText(path));
    }
}
