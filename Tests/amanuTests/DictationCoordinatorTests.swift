@preconcurrency import AVFoundation
import ApplicationServices
import Foundation
import Testing
@testable import amanu

@Suite("Dictation meeting handoff", .serialized, .freshHome)
@MainActor
struct DictationCoordinatorTests {
    @Test("Idle cancellation keeps a prepared model until shutdown drains it")
    func idleCancellationPreservesWarmup() async throws {
        let fixture = try Fixture(blockPreparation: true)
        defer { fixture.shutdown() }
        try await waitForDictation { fixture.prepareGate.hasWaiters }
        fixture.coordinator.cancel()
        fixture.coordinator.suspendShortcuts(true)
        fixture.coordinator.suspendShortcuts(false)
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.coordinator.message.isEmpty)
        fixture.prepareGate.open()
        await fixture.coordinator.waitForShutdown()
        #expect(await fixture.backend.releases == 1)
    }

    @Test("A meeting drains dictation once and finishes it to the clipboard")
    func listeningHandoffPreservesSpeech() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        try await fixture.startListening()
        let coordinator = fixture.coordinator
        var reentered = false
        fixture.state.onCaptureChange = { [weak coordinator] active in
            guard !active, !reentered else { return }
            reentered = true
            coordinator?.meetingWillStart()
        }

        fixture.state.meeting = true
        coordinator.meetingWillStart()
        // These assertions run before yielding: the meeting can open its own
        // microphone as soon as the handoff returns, including the final tail.
        #expect(!fixture.microphone.isRunning)
        #expect(fixture.microphone.stops == 1)
        #expect(coordinator.phase == .processing)
        #expect(fixture.state.captureChanges == [true, false])
        #expect(fixture.state.cues == [fixture.settings.startSound])
        coordinator.meetingWillStart()
        coordinator.stop()
        try await waitForDictation { fixture.decodeGate.hasWaiters }
        let received = await fixture.backend.samples
        #expect(received == [fixture.expectedPCM])
        #expect(fixture.state.clipboardAttempts.isEmpty)

        // Ending the meeting before inference finishes must not restore an
        // automatic paste destination or restart the microphone.
        fixture.state.meeting = false
        try await fixture.complete("Keep everything I said.")
        #expect(coordinator.lastText == "Keep everything I said.")
        #expect(fixture.state.clipboard == "Keep everything I said.")
        #expect(fixture.state.clipboardAttempts.count == 1)
        #expect(fixture.state.pastes.isEmpty)
        #expect(fixture.microphone.starts == 1)
        #expect(fixture.microphone.stops == 1)

        coordinator.meetingWillStart()
        fixture.state.clipboard = "Another clipboard item"
        coordinator.copyLastText()
        #expect(fixture.state.clipboard == "Keep everything I said.")
        #expect(fixture.state.clipboardAttempts.count == 2)
    }

    @Test("A meeting that arrives during inference changes delivery without cancelling it")
    func processingHandoffKeepsInference() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        try await fixture.startListening()
        fixture.coordinator.stop()
        try await waitForDictation { fixture.decodeGate.hasWaiters }
        #expect(fixture.state.cues == [fixture.settings.startSound, fixture.settings.stopSound])

        fixture.state.meeting = true
        fixture.coordinator.meetingWillStart()
        fixture.coordinator.meetingWillStart()
        #expect(fixture.coordinator.phase == .processing)
        #expect(fixture.microphone.stops == 1)
        let releases = await fixture.backend.releases
        #expect(releases == 0)
        try await fixture.complete("The already running decoder finishes.")
        let received = await fixture.backend.samples
        #expect(received.count == 1)
        #expect(fixture.state.pastes.isEmpty)
        #expect(fixture.state.clipboardAttempts == ["The already running decoder finishes."])
    }

    @Test("A meeting cancels a pending microphone permission request before recording")
    func permissionHandoffNeverOpensMicrophone() async throws {
        let fixture = try Fixture(blockPermission: true)
        defer { fixture.shutdown() }
        fixture.coordinator.start()
        try await waitForDictation { fixture.permissionGate.hasWaiters }
        let coordinator = fixture.coordinator
        fixture.state.onCaptureChange = { [weak coordinator] active in
            if !active { coordinator?.meetingWillStart() }
        }
        fixture.state.meeting = true
        fixture.coordinator.meetingWillStart()
        fixture.coordinator.meetingWillStart()
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.microphone.starts == 0)

        fixture.permissionGate.open()
        try await waitForDictation { fixture.state.permissionReturns == 1 }
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.microphone.starts == 0)
        #expect(fixture.state.cues.isEmpty)
        #expect(fixture.state.clipboardAttempts.isEmpty)
        let received = await fixture.backend.samples
        #expect(received.isEmpty)
    }

    @Test("A cold model loads independently while the microphone captures speech")
    func backgroundModelPreparationDoesNotDelayListening() async throws {
        let fixture = try Fixture(blockPreparation: true)
        defer { fixture.shutdown() }
        try await waitForDictation { fixture.prepareGate.hasWaiters }
        try await fixture.startListening()
        #expect(fixture.coordinator.phase == .listening)
        #expect(fixture.microphone.starts == 1)
        fixture.state.meeting = true
        fixture.coordinator.meetingWillStart()
        #expect(fixture.coordinator.phase == .processing)
        #expect(fixture.microphone.stops == 1)
        fixture.prepareGate.open()
        try await fixture.complete("The speech survives a cold model and incoming call.")
        #expect(fixture.coordinator.lastText == "The speech survives a cold model and incoming call.")
        #expect(fixture.state.pastes.isEmpty)
        #expect(fixture.state.clipboardAttempts == ["The speech survives a cold model and incoming call."])
    }

    @Test("A reentrant meeting handoff wins after capture notification but before mic open")
    func handoffBeforeMicrophoneOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let coordinator = fixture.coordinator
        fixture.state.onCaptureChange = { [weak coordinator, state = fixture.state] active in
            guard active else { return }
            state.meeting = true
            coordinator?.meetingWillStart()
        }
        coordinator.start()
        try await waitForDictation { fixture.state.meeting && coordinator.phase == .idle }
        #expect(fixture.microphone.starts == 0)
        #expect(fixture.state.captureChanges == [true, false])
        #expect(fixture.state.clipboardAttempts.isEmpty)
    }

    @Test("Explicit cancellation still discards an interrupted utterance and preserves prior text")
    func userCancellationWinsOverLateResult() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        try await fixture.startListening()
        fixture.coordinator.stop()
        try await fixture.complete("Previous completed text")
        try await fixture.startListening()
        fixture.coordinator.meetingWillStart()
        try await waitForDictation { fixture.decodeGate.hasWaiters }

        fixture.coordinator.cancel()
        await fixture.backend.setResult("Cancelled speech must not be delivered")
        fixture.decodeGate.open()
        try await waitForDictation { await fixture.backend.releases == 1 }
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.coordinator.lastText == "Previous completed text")
        #expect(fixture.state.clipboardAttempts == ["Previous completed text"])
        fixture.state.clipboard = "Changed elsewhere"
        fixture.coordinator.copyLastText()
        #expect(fixture.state.clipboard == "Previous completed text")
    }

    @Test("Interrupted preparation does not erase the previous copyable result")
    func preparingHandoffRetainsLastText() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        try await fixture.startListening()
        fixture.coordinator.stop()
        try await fixture.complete("Previous completed text")
        fixture.permissionGate.close()
        fixture.coordinator.start()
        try await waitForDictation { fixture.permissionGate.hasWaiters }
        #expect(fixture.coordinator.lastText == "Previous completed text")
        fixture.coordinator.meetingWillStart()
        fixture.state.clipboard = "Changed elsewhere"
        fixture.coordinator.copyLastText()
        #expect(fixture.state.clipboard == "Previous completed text")
        #expect(fixture.microphone.starts == 1)
        fixture.permissionGate.open()
        try await waitForDictation { fixture.state.permissionReturns >= 2 }
        #expect(fixture.microphone.starts == 1)
    }

    @Test("An interrupted result remains recoverable when the clipboard write fails")
    func failedClipboardRetainsCompletedText() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        fixture.state.clipboardWorks = false
        try await fixture.startListening()
        fixture.state.meeting = true
        fixture.coordinator.meetingWillStart()
        try await fixture.complete("Recover this dictation", phase: .failed)
        #expect(fixture.coordinator.lastText == "Recover this dictation")
        #expect(fixture.state.clipboard == "Existing clipboard")
        #expect(fixture.state.pastes.isEmpty)

        fixture.state.clipboardWorks = true
        fixture.coordinator.copyLastText()
        #expect(fixture.coordinator.phase == .completed)
        #expect(fixture.state.clipboard == "Recover this dictation")
        #expect(fixture.state.clipboardAttempts == ["Recover this dictation", "Recover this dictation"])
    }

    @Test("The next explicitly started dictation restores the chosen output mode")
    func nextUtteranceCanInsertAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        try await fixture.startListening()
        fixture.coordinator.meetingWillStart()
        try await fixture.complete("Interrupted text")
        #expect(fixture.microphone.starts == 1)
        #expect(fixture.state.pastes.isEmpty)

        try await fixture.startListening()
        fixture.coordinator.stop()
        try await fixture.complete("A new explicit dictation")
        #expect(fixture.coordinator.lastText == "A new explicit dictation")
        #expect(fixture.state.pastes == [42])
        #expect(fixture.state.cues == [fixture.settings.startSound, fixture.settings.startSound,
                                      fixture.settings.stopSound])
    }

    @MainActor
    private final class State {
        var meeting = false
        var permissionReturns = 0
        var captureChanges: [Bool] = []
        var onCaptureChange: ((Bool) -> Void)?
        var cues: [String] = []
        var clipboard = "Existing clipboard"
        var clipboardWorks = true
        var clipboardAttempts: [String] = []
        var pastes: [pid_t] = []
    }

    @MainActor
    private final class Fixture {
        let settings: DictationSettings
        let state = State()
        let permissionGate: DictationCoordinatorGate
        let prepareGate: DictationCoordinatorGate
        let decodeGate = DictationCoordinatorGate()
        let backend: DictationCoordinatorRecognizer
        let microphone: DictationCoordinatorMicrophone
        let coordinator: DictationCoordinator
        let expectedPCM = [Float](repeating: 0.2, count: 3_200) + [Float](repeating: 0.4, count: 800)

        init(blockPermission: Bool = false, blockPreparation: Bool = false) throws {
            var settings = DictationSettings.defaults
            settings.enabled = true
            settings.outputMode = .insertAtCursor
            settings.audioCuesEnabled = true
            settings.cueVolume = 0.5
            try DictationSettingsStore.save(settings)
            self.settings = settings
            let state = self.state
            permissionGate = DictationCoordinatorGate(isOpen: !blockPermission)
            prepareGate = DictationCoordinatorGate(isOpen: !blockPreparation)
            let permissionGate = self.permissionGate
            backend = DictationCoordinatorRecognizer(preparation: prepareGate, decoding: decodeGate)
            let backend = self.backend
            microphone = DictationCoordinatorMicrophone(
                initial: try Self.buffer(Array(expectedPCM.prefix(3_200))),
                final: try Self.buffer(Array(expectedPCM.suffix(800))))
            let microphone = self.microphone
            let capture = DictationAudioCapture(environment: .init(
                inputs: { [.init(id: 1, uid: "test-mic", name: "Test microphone", inputChannels: 1, outputChannels: 0)] },
                defaultInput: { 1 }, preferredInput: { nil }, excludedInputs: { [] }, now: { 1 },
                makeStream: { _, sink in microphone.sink = sink; return microphone }))
            let element = AXUIElementCreateApplication(42)
            let delivery = DictationTextDelivery(environment: .init(
                accessibilityGranted: { true }, frontmostPID: { 42 }, focusedElement: { _ in element },
                field: { _ in .init(editable: true, secure: false, selection: .init(location: 0, length: 0)) },
                terminalApplication: { _ in false }, sameElement: { CFEqual($0, $1) },
                writeClipboard: { text in
                    state.clipboardAttempts.append(text)
                    guard state.clipboardWorks else { return false }
                    state.clipboard = text
                    return true
                }, postPaste: { state.pastes.append($0); return true }))
            coordinator = DictationCoordinator(
                capture: capture, transcriber: DictationTranscriber { _ in backend }, delivery: delivery,
                controls: .init(), microphoneAccess: {
                    await permissionGate.wait()
                    state.permissionReturns += 1
                    return true
                }, cuePlayer: { name, _ in state.cues.append(name); return 0 })
            coordinator.isMeetingRecording = { state.meeting }
            coordinator.onCaptureChange = { active in
                state.captureChanges.append(active)
                state.onCaptureChange?(active)
            }
            coordinator.activate()
        }

        func startListening() async throws {
            decodeGate.close()
            coordinator.start()
            try await waitForDictation { self.coordinator.phase == .listening }
        }

        func complete(_ text: String, phase: DictationPhase = .completed) async throws {
            try await waitForDictation { self.decodeGate.hasWaiters }
            await backend.setResult(text)
            decodeGate.open()
            try await waitForDictation { self.coordinator.phase == phase }
        }

        func shutdown() {
            state.onCaptureChange = nil
            coordinator.shutdown()
            permissionGate.open()
            prepareGate.open()
            decodeGate.open()
        }

        private static func buffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
            let format = try #require(AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for (index, sample) in samples.enumerated() { buffer.floatChannelData![0][index] = sample }
            return buffer
        }
    }
}

private final class DictationCoordinatorMicrophone: DictationMicrophoneStream {
    let initial: AVAudioPCMBuffer
    let final: AVAudioPCMBuffer
    var sink: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var isRunning = false

    init(initial: AVAudioPCMBuffer, final: AVAudioPCMBuffer) { self.initial = initial; self.final = final }
    func start() throws { starts += 1; isRunning = true; sink?(initial) }
    func stop() { stops += 1; isRunning = false; sink?(final) }
}

private actor DictationCoordinatorRecognizer: DictationRecognitionBackend {
    let preparation: DictationCoordinatorGate
    let decoding: DictationCoordinatorGate
    private var result = "Recognized text"
    private(set) var samples: [[Float]] = []
    private(set) var releases = 0

    init(preparation: DictationCoordinatorGate, decoding: DictationCoordinatorGate) {
        self.preparation = preparation
        self.decoding = decoding
    }
    func prepare() async throws { await preparation.wait() }
    func transcribe(samples: [Float], language: String?) async throws -> String {
        self.samples.append(samples)
        // Deliberately ignore cancellation like a native call already in flight.
        // The real transcriber/coordinator must reject its late result.
        await decoding.wait()
        return result
    }
    func setResult(_ value: String) { result = value }
    func release() async { releases += 1 }
}

private final class DictationCoordinatorGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(isOpen: Bool = false) { self.isOpen = isOpen }
    var hasWaiters: Bool { lock.withLock { !waiters.isEmpty } }
    func close() { lock.withLock { isOpen = false } }
    func open() {
        let waiting = lock.withLock {
            isOpen = true
            let waiting = waiters
            waiters = []
            return waiting
        }
        for continuation in waiting { continuation.resume() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            let waiting = lock.withLock {
                guard !isOpen else { return false }
                waiters.append(continuation)
                return true
            }
            if !waiting { continuation.resume() }
        }
    }
}

private enum DictationCoordinatorWaitFailure: Error { case timedOut }

@MainActor
private func waitForDictation(_ condition: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw DictationCoordinatorWaitFailure.timedOut }
        try await Task.sleep(for: .milliseconds(1))
    }
}
