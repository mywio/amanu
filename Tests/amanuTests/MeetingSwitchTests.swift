import Foundation
import Testing
@testable import amanu

@MainActor @Test func parkedRecordingKeepsItsMutesAndFolder() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let mic = FakeMicRecorder(), output = FakeSystemRecorder()
    let a = try RecordingSession(root: root, mic: mic, system: output)
    try a.start()
    a.setMuted(true, for: .mic)
    a.pause()
    #expect(mic.isMuted && output.isMuted)
    let b = try RecordingSession(root: root, mic: FakeMicRecorder(), system: FakeSystemRecorder())
    try b.start()
    #expect(a.dir != b.dir)
    #expect(a.live !== b.live)
    #expect(a.progress !== b.progress)
    b.pause()
    a.resume()
    #expect(mic.isMuted && !output.isMuted)
    #expect(b.stop())
    #expect(!a.isPaused)
    #expect(a.stop())
    let pauses = SessionState.value(a.dir, "recording_pauses") as? [[String: Int]]
    #expect(pauses?.count == 1)
}

@Test func transcriptMarksGapBeforeResumedSpeech() {
    let transcript = Transcript(engine: "test", model: "test", created_at: "",
        segments: [.init(speaker: "me", start_ms: 901000, end_ms: 902000, text: "back")],
        recording_pauses: [.init(start_ms: 600000, end_ms: 900000)])
    let text = transcript.rendered(title: "A", names: nil)
    #expect(text.contains("10:00.000–15:00.000"))
    #expect(text.components(separatedBy: "back").first?.contains("Recording paused") == true)
}
