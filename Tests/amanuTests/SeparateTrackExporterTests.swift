import AVFoundation
import Foundation
import Testing

@testable import amanu

struct SeparateTrackExporterTests {
    @Test("Exports independently decodable aligned mono files and is idempotent")
    func alignedAudio() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mywio-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rate = 48_000.0
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate,
            channels: 2, interleaved: false))
        let archive = dir.appendingPathComponent("audio.m4a")
        var out: AVAudioFile? = try AVAudioFile(forWriting: archive, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        for chunk in 0..<20 {
            block.frameLength = 4_800
            for i in 0..<4_800 {
                let t = Double(chunk * 4_800 + i) / rate
                block.floatChannelData![0][i] = Float(sin(2 * .pi * 220 * t) * 0.35)
                block.floatChannelData![1][i] = Float(sin(2 * .pi * 660 * t) * 0.35)
            }
            try out!.write(from: block)
        }
        try JSONSerialization.data(withJSONObject: [
            "files": ["mic": "audio.m4a", "system": "audio.m4a"],
            "duration_seconds": 2.0,
        ]).write(to: dir.appendingPathComponent("meta.json"))
        // Release the writer before opening the archive for reading.
        out = nil

        try SeparateTrackExporter.exportOrThrow(sessionDir: dir)
        try SeparateTrackExporter.exportOrThrow(sessionDir: dir)
        let input = try AVAudioFile(forReading: dir.appendingPathComponent("input.m4a"))
        let output = try AVAudioFile(forReading: dir.appendingPathComponent("output.m4a"))
        #expect(input.processingFormat.channelCount == 1)
        #expect(output.processingFormat.channelCount == 1)
        #expect(abs(Double(input.length) / input.processingFormat.sampleRate
                    - Double(output.length) / output.processingFormat.sampleRate) < 0.02)
        #expect(FileManager.default.fileExists(atPath: archive.path))
        let state = try #require(SessionState.read(dir))
        let exports = try #require(state["separate_audio"] as? [String: Any])
        #expect(exports["input"] as? String == "input.m4a")
        #expect(exports["output"] as? String == "output.m4a")
    }
}
