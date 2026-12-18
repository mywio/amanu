import Foundation

/// Canonical transcript. Property names are the JSON schema — this struct
/// exists to be serialized.
struct Transcript: Codable {
    struct Segment: Codable {
        let speaker: String
        let start_ms: Int
        let end_ms: Int
        let text: String
    }

    let engine: String
    let model: String
    let created_at: String
    let segments: [Segment]
    struct Pause: Codable {
        let start_ms: Int
        let end_ms: Int
        var label: String {
            "[\(Transcript.markerClock(start_ms))–\(Transcript.markerClock(end_ms))] Recording paused · no audio captured"
        }
    }
    var recording_pauses: [Pause]? = nil
    var meeting_mic_intervals: [MeetingMicInterval]? = nil

    /// Render transcript.md, then write transcript.json as the completion
    /// marker. Both writes are atomic (temp file + rename), and writing the
    /// JSON last is what makes the ordering matter: resumePending treats its
    /// presence as "done", so writing it first meant a failed markdown write
    /// retired the session permanently with half its artifacts.
    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(self)

        try writeMarkdown(to: dir, names: SpeakerNames.read(from: dir))
        try json
            .write(to: dir.appendingPathComponent("transcript.json"), options: .atomic)
    }

    /// Render transcript.md against whatever names are known, which is what
    /// makes naming re-runnable: the JSON keeps the recognizer's own labels
    /// for ever, and the readable file is regenerated from it whenever a name
    /// is learned or corrected.
    func writeMarkdown(to dir: URL, names: SpeakerNames?) throws {
        let title = SessionState.value(dir, "transcript_session_name") as? String ?? dir.lastPathComponent
        try Data(rendered(title: title, names: names).utf8)
            .write(to: dir.appendingPathComponent("transcript.md"), options: .atomic)
    }

    /// A copy with each label replaced by its known name, for readers that
    /// take the speaker straight off the segment — the summarizer, mainly,
    /// which writes "Фёдор will send the contract" only if that is what it was
    /// given to read.
    func named(with names: SpeakerNames?) -> Transcript {
        guard let names else { return self }
        return Transcript(
            engine: engine,
            model: model,
            created_at: created_at,
            segments: segments.map {
                Segment(
                    speaker: names.name(for: $0.speaker),
                    start_ms: $0.start_ms,
                    end_ms: $0.end_ms,
                    text: $0.text
                )
            },
            recording_pauses: recording_pauses,
            meeting_mic_intervals: meeting_mic_intervals
        )
    }

    func rendered(title: String, names: SpeakerNames?) -> String {
        var lines = ["# \(title)", "", "engine: \(engine) (\(model))"]
        // A roster only earns its place when it says something the body
        // doesn't: which label a name stands for.
        let named = (names?.speakers ?? [:]).compactMap { label, entry in
            entry.name.map { "\(label) → \($0)" }
        }.sorted()
        if !named.isEmpty {
            lines.append("speakers: " + named.joined(separator: ", "))
        }
        lines.append("")
        let turns = Self.formatsTurns(engine) ? paragraphs(names: names) : segments.map {
            Paragraph(speaker: names?.name(for: $0.speaker) ?? $0.speaker,
                      start_ms: $0.start_ms, end_ms: $0.end_ms, text: $0.text)
        }
        var pauses = (recording_pauses ?? []).makeIterator()
        var pause = pauses.next()
        var markers = (meeting_mic_intervals ?? []).makeIterator()
        var marker = markers.next()
        func emitMarkers(through time: Int) {
            while let gap = pause, gap.start_ms <= time {
                lines += ["*\(gap.label)*", ""]
                pause = pauses.next()
            }
            while let current = marker, current.start_ms <= time {
                let range = Self.markerClock(current.start_ms) + "–" + Self.markerClock(current.end_ms)
                lines += ["*[\(range)] \(current.marker)*", ""]
                marker = markers.next()
            }
        }
        for turn in turns {
            emitMarkers(through: turn.start_ms)
            lines += ["**[\(Self.clock(turn.start_ms))] \(turn.speaker):** \(turn.text)", ""]
        }
        emitMarkers(through: .max)
        return lines.joined(separator: "\n")
    }

    /// The engines whose diarized output is shaped into turns for reading:
    /// both can return a short utterance for every few words, and both keep
    /// those timestamps in transcript.json untouched.
    static func formatsTurns(_ engine: String) -> Bool {
        engine == "assemblyai" || engine == "elevenlabs"
    }

    /// AssemblyAI can return one diarized utterance per word. Keep those
    /// timestamps in transcript.json, but present continuous speech as a turn.
    /// A brief interjection by another speaker does not split that turn.
    private func paragraphs(names: SpeakerNames?) -> [Paragraph] {
        var result: [Paragraph] = []
        var lastBySpeaker: [String: Int] = [:]
        for segment in segments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let speaker = names?.name(for: segment.speaker) ?? segment.speaker
            if let index = lastBySpeaker[speaker],
               segment.start_ms - result[index].end_ms <= 1_500 {
                let separator = text.first.map { ",.!?;:…)]}»".contains($0) } == true ? "" : " "
                result[index].text += separator + text
                result[index].end_ms = max(result[index].end_ms, segment.end_ms)
            } else {
                lastBySpeaker[speaker] = result.count
                result.append(Paragraph(
                    speaker: speaker,
                    start_ms: segment.start_ms,
                    end_ms: segment.end_ms,
                    text: text))
            }
        }
        return result
    }

    private struct Paragraph {
        let speaker: String
        let start_ms: Int
        var end_ms: Int
        var text: String
    }

    private static func markerClock(_ ms: Int) -> String {
        clock(ms) + String(format: ".%03d", ms % 1000)
    }

    private static func clock(_ ms: Int) -> String {
        let total = ms / 1000
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
