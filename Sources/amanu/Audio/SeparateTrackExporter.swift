import AVFoundation
import Foundation

/// Produces two independently transcribable, timeline-aligned files from
/// Amanu's validated stereo archive. Deliberately additive: the original
/// audio.m4a remains the source of truth for Amanu's existing transcription,
/// recovery, and reprocessing paths. GCS consumers upload input/output only.
enum SeparateTrackExporter {
    private static let outputs = [(channel: 0, name: "input.m4a"),
                                  (channel: 1, name: "output.m4a")]

    static func export(sessionDir dir: URL) {
        do {
            try exportOrThrow(sessionDir: dir)
        } catch {
            appendSessionLog("separate-track export failed (stereo archive retained): \(error)", to: dir)
        }
    }

    static func exportOrThrow(sessionDir dir: URL) throws {
        let fm = FileManager.default
        let archiveURL = dir.appendingPathComponent("audio.m4a")
        let source = try AVAudioFile(forReading: archiveURL)
        guard source.processingFormat.channelCount == 2, source.length > 0 else {
            throw ExportError.invalidArchive
        }
        let duration = Double(source.length) / source.processingFormat.sampleRate

        // Either both outputs are valid, or both are regenerated. A process
        // dying halfway through an export can safely retry it on next launch.
        var ready = true
        for item in outputs {
            let url = dir.appendingPathComponent(item.name)
            guard let file = try? AVAudioFile(forReading: url),
                  file.processingFormat.channelCount == 1,
                  file.length > 0,
                  abs(Double(file.length) / file.processingFormat.sampleRate - duration) < 0.1
            else { ready = false; break }
        }

        if !ready {
            var temporary: [URL] = []
            defer { for file in temporary { try? fm.removeItem(at: file) } }
            for item in outputs {
                let temp = dir.appendingPathComponent(".\(item.name).tmp.m4a")
                try? fm.removeItem(at: temp)
                temporary.append(temp)
                try AudioChannelExtractor.extract(
                    channel: item.channel, from: archiveURL, to: temp)
                let decoded = try AVAudioFile(forReading: temp)
                let extractedDuration = Double(decoded.length) / decoded.processingFormat.sampleRate
                guard decoded.processingFormat.channelCount == 1,
                      abs(extractedDuration - duration) < 0.1
                else { throw ExportError.badDuration(item.name) }
            }
            // Archive is never removed; an interrupted rename remains
            // recoverable and the next export regenerates both files.
            for (item, temp) in zip(outputs, temporary) {
                let destination = dir.appendingPathComponent(item.name)
                try? fm.removeItem(at: destination)
                try fm.moveItem(at: temp, to: destination)
            }
        }

        try SessionState.amend(dir, with: [
            "separate_audio": [
                "input": "input.m4a",
                "output": "output.m4a",
                "timeline": "aligned-to-session-start",
                "duration_seconds": duration,
                "source": "audio.m4a",
            ],
        ])
    }

    enum ExportError: Error {
        case invalidArchive
        case badDuration(String)
    }
}
