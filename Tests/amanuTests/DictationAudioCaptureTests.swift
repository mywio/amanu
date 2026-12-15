@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import amanu

struct DictationAudioCaptureTests {
    @Test("Audio buffers stop at their cap without discarding the beginning")
    func preservesBoundedUtterance() throws {
        let buffer = DictationSampleBuffer(maximumSamples: 10)
        buffer.append(try mono([1, 2, 3, 4, 5, 6]), at: 1)
        buffer.append(try mono([7, 8, 9, 10, 11, 12]), at: 2)
        buffer.append(try mono([13, 14]), at: 3)
        #expect(buffer.snapshot.sampleCount == 10)
        #expect(buffer.snapshot.reachedLimit)
        #expect(buffer.snapshot.lastBufferAt == 2)
        #expect(buffer.takeSamples() == (1...10).map(Float.init))
        #expect(buffer.takeSamples().isEmpty)
        buffer.append(try mono([15]), at: 4)
        #expect(buffer.takeSamples().isEmpty)
    }

    @Test("Cancellation discards samples and rejects callbacks that arrive later")
    func cancelDiscardsSamples() throws {
        let buffer = DictationSampleBuffer(maximumSamples: 10)
        buffer.append(try mono([0.2, 0.3]), at: 1)
        buffer.discard()
        buffer.append(try mono([0.4]), at: 2)
        #expect(buffer.snapshot.sampleCount == 0)
        #expect(buffer.takeSamples().isEmpty)
    }

    @Test("Invalid PCM is reported instead of reaching a native recognizer")
    func rejectsInvalidPCM() throws {
        let buffer = DictationSampleBuffer(maximumSamples: 10)
        buffer.append(try mono([0.2, .nan]), at: 1)
        #expect(buffer.snapshot.failure == .invalidAudio)
        #expect(buffer.snapshot.sampleCount == 0)
    }

    @Test("Native stereo preserves either microphone channel at 16 kHz", arguments: [0, 1])
    func nativeStereoConversion(activeChannel: Int) throws {
        let native = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
            channels: 2, interleaved: false))
        let target = try #require(HALMicrophoneCapture.monoOutputFormat(
            from: native, existingSampleRate: DictationSampleBuffer.sampleRate))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: native, frameCapacity: 48_000))
        input.frameLength = 48_000
        for index in 0..<48_000 {
            input.floatChannelData![0][index] = activeChannel == 0 ? 0.5 : 0
            input.floatChannelData![1][index] = activeChannel == 1 ? 0.5 : 0
        }
        let converter = try #require(HALMicrophoneCapture.monoConverter(from: native, to: target))
        let output = try #require(AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16_256))
        final class Feed: @unchecked Sendable { var supplied = false }
        let feed = Feed()
        var error: NSError?
        converter.convert(to: output, error: &error) { _, state in
            guard !feed.supplied else {
                state.pointee = .endOfStream
                return nil
            }
            feed.supplied = true
            state.pointee = .haveData
            return input
        }
        #expect(error == nil)
        #expect(output.format.sampleRate == 16_000)
        #expect(output.format.channelCount == 1)
        let buffer = DictationSampleBuffer(maximumSamples: 16_000)
        buffer.append(output, at: 1)
        let samples = buffer.takeSamples()
        #expect(samples.count >= 15_900 && samples.count <= 16_000)
        let settled = samples.dropFirst(1_000).prefix(10_000)
        let allFinite = settled.allSatisfy(\.isFinite)
        #expect(allFinite)
        let mean = settled.reduce(0, +) / Float(settled.count)
        // Core Audio chooses the mix coefficients. Either isolated channel
        // must remain audible instead of being dropped by channel remapping.
        #expect(mean > 0.1 && mean < 0.55)
    }

    @Test("Explicit microphone exclusions cannot fall back silently")
    @MainActor
    func microphoneSelection() throws {
        let devices = [device(1, "built-in"), device(2, "broken-headset")]
        #expect(throws: DictationCaptureFailure.microphoneExcluded) {
            try DictationAudioCapture.chooseInput(
                requestedUID: "broken-headset", preferredUID: "built-in", defaultInput: 2,
                inputs: devices, excluded: ["broken-headset"])
        }
        let selected = try DictationAudioCapture.chooseInput(
            requestedUID: nil, preferredUID: "built-in", defaultInput: 2,
            inputs: devices, excluded: ["broken-headset"])
        #expect(selected.uid == "built-in")
        #expect(throws: DictationCaptureFailure.microphoneUnavailable) {
            try DictationAudioCapture.chooseInput(
                requestedUID: "missing", preferredUID: "built-in", defaultInput: 1,
                inputs: devices, excluded: [])
        }
    }

    @Test("Stop drains the microphone before returning the utterance")
    @MainActor
    func stopDrainsLastCallback() throws {
        let initial = try mono([0.1, 0.2])
        let final = try mono([0.3, 0.4])
        let environment = DictationAudioCapture.Environment(
            inputs: { [device(1, "built-in")] }, defaultInput: { 1 },
            preferredInput: { nil }, excludedInputs: { [] }, now: { 1 },
            makeStream: { _, sink in DictationFakeMicrophone(initial: initial, final: final, sink: sink) })
        let capture = DictationAudioCapture(environment: environment)
        try capture.start(settings: .defaults)
        #expect(capture.failure == nil)
        #expect(capture.stop() == [0.1, 0.2, 0.3, 0.4])
        #expect(capture.stop().isEmpty)
    }

    @Test("A microphone that supplies no buffers fails visibly")
    @MainActor
    func reportsNoBuffers() throws {
        let clock = DictationTestClock()
        let environment = DictationAudioCapture.Environment(
            inputs: { [device(1, "built-in")] }, defaultInput: { 1 },
            preferredInput: { nil }, excludedInputs: { [] }, now: { clock.now },
            makeStream: { _, sink in DictationFakeMicrophone(initial: nil, final: nil, sink: sink) })
        let capture = DictationAudioCapture(environment: environment)
        try capture.start(settings: .defaults)
        clock.advance(4)
        #expect(capture.failure == .noAudio)
        #expect(capture.stop().isEmpty)
        #expect(capture.failure == .noAudio)
    }

    @Test("A disconnected or stalled microphone cannot return a partial utterance", arguments: [false, true])
    @MainActor
    func interruptedCapture(deviceRemoved: Bool) throws {
        let clock = DictationTestClock()
        let initial = try mono([0.2, 0.3])
        var connected = true
        let environment = DictationAudioCapture.Environment(
            inputs: { connected ? [device(1, "built-in")] : [] }, defaultInput: { 1 },
            preferredInput: { nil }, excludedInputs: { [] }, now: { clock.now },
            makeStream: { _, sink in DictationFakeMicrophone(initial: initial, final: nil, sink: sink) })
        let capture = DictationAudioCapture(environment: environment)
        try capture.start(settings: .defaults)
        connected = !deviceRemoved
        clock.advance(4)
        #expect(capture.failure == (deviceRemoved ? .microphoneDisconnected : .stalled))
        #expect(capture.stop().isEmpty)
    }

    @Test("An invalid final callback is rejected after the HAL queue drains")
    @MainActor
    func failureDuringDrain() throws {
        let initial = try mono([0.1, 0.2])
        let final = try mono([.nan])
        let environment = DictationAudioCapture.Environment(
            inputs: { [device(1, "built-in")] }, defaultInput: { 1 },
            preferredInput: { nil }, excludedInputs: { [] }, now: { 1 },
            makeStream: { _, sink in DictationFakeMicrophone(initial: initial, final: final, sink: sink) })
        let capture = DictationAudioCapture(environment: environment)
        try capture.start(settings: .defaults)
        #expect(capture.failure == nil)
        #expect(capture.stop().isEmpty)
        #expect(capture.failure == .invalidAudio)
    }

    private func mono(_ values: [Float]) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
            channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count)))
        buffer.frameLength = AVAudioFrameCount(values.count)
        for (index, value) in values.enumerated() { buffer.floatChannelData![0][index] = value }
        return buffer
    }

    private func device(_ id: AudioObjectID, _ uid: String) -> AudioDevices.Descriptor {
        .init(id: id, uid: uid, name: uid, inputChannels: 1, outputChannels: 0)
    }
}

private final class DictationFakeMicrophone: DictationMicrophoneStream {
    let initial: AVAudioPCMBuffer?
    let final: AVAudioPCMBuffer?
    let sink: @Sendable (AVAudioPCMBuffer) -> Void
    private var stopped = false

    init(initial: AVAudioPCMBuffer?, final: AVAudioPCMBuffer?,
         sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.initial = initial
        self.final = final
        self.sink = sink
    }

    func start() throws { if let initial { sink(initial) } }
    func stop() {
        guard !stopped else { return }
        stopped = true
        if let final { sink(final) }
    }
}

private final class DictationTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 1
    var now: TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}
