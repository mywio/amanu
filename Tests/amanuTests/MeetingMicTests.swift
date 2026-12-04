import AVFoundation
import Foundation
import Testing

@testable import amanu

struct MeetingMicTests {
    @Test func readsLocalControlsOnly() {
        #expect(MeetingClient.teams.micState(label: "Unmute mic (⌘+Shift+M)", identifier: "") == .muted)
        #expect(MeetingClient.slack.micState(label: "Mute your microphone", identifier: "") == .unmuted)
        #expect(MeetingClient.meet.micState(label: "Turn on microphone (⌘ + d)", identifier: "") == .muted)
        #expect(MeetingClient.teams.micState(label: "Mute", identifier: "microphone-button") == .unmuted)
        for unrelated in ["Mute", "Mute all", "Unmute Alice", "Mute notifications", "Turn off camera"] {
            #expect(MeetingClient.teams.micState(label: unrelated, identifier: "") == nil)
        }
        #expect(MeetingClient.web(URL(string: "https://meet.google.com/abc-defg-hij")) == .meet)
        #expect(MeetingClient.web(URL(string: "https://meet.google.com.example.org/")) == nil)
        #expect(MeetingClient.web(URL(string: "https://app.slack.com/client/T/huddle")) == .slack)
        #expect(MeetingClient.slack.isLeaveControl("Leave huddle"))
        #expect(!MeetingClient.meet.isLeaveControl("Join now"))
        #expect(MeetingMicTarget(families: [], link: nil) == nil)
        #expect(MeetingMicTarget(families: ["us.zoom.xos"], link: nil) == nil)
        #expect(MeetingMicTarget(families: [], link: "https://meet.google.com/abc-defg-hij") != nil)
        #expect(MeetingMicTarget(families: ["com.microsoft.teams2.helper"], link: nil)?.bundles.contains("com.microsoft.teams2") == true)
    }

    @Test func lateMuteRedactsPendingPCMAndRetainsFrameCounts() throws {
        let gate = MeetingMicGate()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        input.frameLength = 160
        input.floatChannelData![0].update(repeating: 0.75, count: 160)
        var peaks: [Float] = []
        var frames: [AVAudioFrameCount] = []
        func feed(_ time: Double) {
            gate.receive(input, now: time) { buffer in
                peaks.append(AudioLevel.peak(of: buffer)!)
                frames.append(buffer.frameLength)
            }
        }
        feed(1) // no observation yet
        gate.observe(.unmuted, sampledAt: 2, now: 2)
        feed(2.005) // straddles unmute
        feed(2.05)
        #expect(peaks == [0, 0]) // pending speech has not reached either consumer
        gate.observe(.unmuted, sampledAt: 2.1, now: 2.1)
        feed(2.15)
        gate.observe(.muted, sampledAt: 2.2, now: 2.2)
        feed(2.25)
        gate.observe(.unverified, sampledAt: 2.3, now: 2.3)
        feed(2.35)
        gate.observe(.unmuted, sampledAt: 3, now: 3)
        feed(3.1)
        gate.observe(.unmuted, sampledAt: 5, now: 5) // stale interval
        feed(5.1)
        gate.close() // stop with unconfirmed audio
        #expect(peaks == [0, 0, 0.75, 0, 0, 0, 0, 0])
        #expect(frames == Array(repeating: 160, count: 8))
    }

    @MainActor @Test func recordingRoundTripsIntervalsWithoutMutingSystemTrack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mic = FakeMicRecorder(), system = FakeSystemRecorder()
        let context = MeetingContext(app: "Teams", appFamilies: ["com.microsoft.teams"])
        let session = try RecordingSession(root: root, context: context, mic: mic, system: system)
        try session.start()
        #expect(mic.meetingMicGate != nil)
        #expect(session.meetingMicState == .unverified)
        let origin = session.startedAt
        mic.firstBufferAt = origin
        system.firstBufferAt = origin
        session.noteMeetingMic(.muted, at: origin.addingTimeInterval(1))
        #expect(!session.noteMeetingMic(.muted, at: origin.addingTimeInterval(1.5)))
        session.pause()
        session.resume()
        #expect(session.meetingMicState == .muted)
        #expect(!system.isMuted)
        session.noteMeetingMic(.unmuted, at: origin.addingTimeInterval(2))
        #expect(session.stop())
        let intervals = try #require(try SessionMeta.read(from: session.dir).meetingMicIntervals)
        #expect(intervals == [
            MeetingMicInterval(start_ms: 0, end_ms: 1000, state: .unverified),
            MeetingMicInterval(start_ms: 1000, end_ms: 2000, state: .muted),
        ])
        let transcript = Transcript(engine: "test", model: "test", created_at: "", segments: [
            .init(speaker: "them", start_ms: 1100, end_ms: 1900, text: "Still here")
        ], meeting_mic_intervals: intervals)
        try transcript.write(to: session.dir)
        let saved = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: session.dir.appendingPathComponent("transcript.json")))
        #expect(saved.meeting_mic_intervals == intervals)
        let text = saved.rendered(title: "Call", names: nil)
        #expect(text.contains("[0:01.000–0:02.000] Meeting microphone muted"))
        #expect(text.contains("them:** Still here"))
    }
}
