@preconcurrency import AVFoundation
import CoreAudio
import Foundation

enum DictationCaptureFailure: Error, LocalizedError, Equatable {
    case noMicrophone
    case microphoneUnavailable
    case microphoneExcluded
    case microphoneDisconnected
    case noAudio
    case stalled
    case invalidAudio

    var errorDescription: String? {
        switch self {
        case .noMicrophone:
            return localised("No enabled microphone is available for dictation.",
                             "Нет доступного включённого микрофона для диктовки.")
        case .microphoneUnavailable:
            return localised("The selected dictation microphone is not connected.",
                             "Выбранный микрофон для диктовки не подключён.")
        case .microphoneExcluded:
            return localised("The dictation microphone is excluded in Audio routing.",
                             "Микрофон для диктовки отключён в настройках аудио.")
        case .microphoneDisconnected:
            return localised("The microphone disconnected. Start dictation again after reconnecting it.",
                             "Микрофон отключился. Подключите его и начните диктовку снова.")
        case .noAudio:
            return localised("The microphone did not provide audio. Check microphone access and the selected device.",
                             "Микрофон не передал звук. Проверьте доступ к микрофону и выбранное устройство.")
        case .stalled:
            return localised("The microphone stopped providing audio. Start dictation again.",
                             "Микрофон перестал передавать звук. Начните диктовку снова.")
        case .invalidAudio:
            return localised("The microphone returned an unsupported audio buffer.",
                             "Микрофон вернул неподдерживаемый аудиобуфер.")
        }
    }
}

protocol DictationMicrophoneStream: AnyObject {
    func start() throws
    func stop()
}

extension HALMicrophoneCapture: DictationMicrophoneStream {}

/// Owns only a bounded audio buffer. The HAL callback copies normalized PCM
/// into preallocated storage; it never starts recognition or opens a file.
@MainActor
final class DictationAudioCapture {
    typealias Failure = DictationCaptureFailure
    typealias Sink = @Sendable (AVAudioPCMBuffer) -> Void

    @MainActor
    struct Environment {
        var inputs: () -> [AudioDevices.Descriptor]
        var defaultInput: () -> AudioObjectID?
        var preferredInput: () -> String?
        var excludedInputs: () -> Set<String>
        var now: @Sendable () -> TimeInterval
        var makeStream: (AudioObjectID, @escaping Sink) throws -> any DictationMicrophoneStream

        static var live: Environment {
            Environment(
                inputs: { AudioDevices.all().filter(\.isInput) },
                defaultInput: { AudioDevices.defaultInput() },
                preferredInput: { AudioDevicePreferences.preferredInputUID() },
                excludedInputs: { AudioDevicePreferences.excludedInputs() },
                now: { ProcessInfo.processInfo.systemUptime },
                makeStream: { device, sink in
                    try HALMicrophoneCapture(
                        deviceID: device, existingSampleRate: DictationSampleBuffer.sampleRate,
                        sink: sink)
                })
        }
    }

    private let environment: Environment
    private var stream: (any DictationMicrophoneStream)?
    private var buffer: DictationSampleBuffer?
    private var selected: AudioDevices.Descriptor?
    private var startedAt: TimeInterval?
    private var maximumDuration: TimeInterval = 0
    private var terminalFailure: Failure?
    private var lastDeviceCheck: TimeInterval?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    var level: Double { buffer?.snapshot.level ?? 0 }

    var elapsedSeconds: Double {
        guard let startedAt else { return 0 }
        return max(0, environment.now() - startedAt)
    }

    var reachedLimit: Bool {
        guard stream != nil else { return false }
        return buffer?.snapshot.reachedLimit == true || elapsedSeconds >= maximumDuration
    }

    /// The controller polls this alongside the meter. A stream failure is
    /// sticky so stopping cannot turn a truncated utterance into success.
    var failure: Failure? {
        if let terminalFailure { return terminalFailure }
        guard stream != nil, let buffer, let startedAt, let selected else { return nil }
        let snapshot = buffer.snapshot
        if let failure = snapshot.failure {
            terminalFailure = failure
            return failure
        }
        let now = environment.now()
        if lastDeviceCheck == nil || now - (lastDeviceCheck ?? now) >= 1 {
            lastDeviceCheck = now
            if environment.excludedInputs().contains(selected.uid) {
                terminalFailure = .microphoneExcluded
            } else if !environment.inputs().contains(where: {
                $0.id == selected.id && $0.uid == selected.uid
            }) {
                terminalFailure = .microphoneDisconnected
            }
        }
        if terminalFailure == nil, !snapshot.reachedLimit {
            if snapshot.lastBufferAt == nil, now - startedAt >= 3 {
                terminalFailure = .noAudio
            } else if let last = snapshot.lastBufferAt, now - last >= 3 {
                terminalFailure = .stalled
            }
        }
        return terminalFailure
    }

    func start(settings: DictationSettings) throws {
        cancel()
        let settings = try settings.validated()
        let sampleLimit = settings.maximumAudioSamples
        let excluded = environment.excludedInputs()
        let inputs = environment.inputs()
        let device = try Self.chooseInput(
            requestedUID: settings.microphoneUID,
            preferredUID: environment.preferredInput(),
            defaultInput: environment.defaultInput(), inputs: inputs, excluded: excluded)
        let samples = DictationSampleBuffer(maximumSamples: sampleLimit)
        let clock = environment.now
        let capture = try environment.makeStream(device.id) { audio in
            samples.append(audio, at: clock())
        }
        buffer = samples
        selected = device
        maximumDuration = settings.effectiveDurationSeconds
        startedAt = clock()
        stream = capture
        do {
            try capture.start()
        } catch {
            cancel()
            throw error
        }
    }

    func stop() -> [Float] {
        _ = failure
        // HAL stops and drains its callback queue before samples are moved
        // out. No callback can subsequently append to the returned array.
        stream?.stop()
        stream = nil
        if terminalFailure == nil { terminalFailure = buffer?.snapshot.failure }
        let samples: [Float]
        if terminalFailure == nil {
            samples = buffer?.takeSamples() ?? []
        } else {
            buffer?.discard()
            samples = []
        }
        buffer = nil
        selected = nil
        startedAt = nil
        return samples
    }

    func cancel() {
        stream?.stop()
        stream = nil
        buffer?.discard()
        buffer = nil
        selected = nil
        startedAt = nil
        terminalFailure = nil
        lastDeviceCheck = nil
    }

    static func chooseInput(
        requestedUID: String?, preferredUID: String?, defaultInput: AudioObjectID?,
        inputs: [AudioDevices.Descriptor], excluded: Set<String>
    ) throws -> AudioDevices.Descriptor {
        if let requestedUID, !requestedUID.isEmpty {
            guard !excluded.contains(requestedUID) else { throw Failure.microphoneExcluded }
            guard let device = inputs.first(where: { $0.uid == requestedUID && $0.isInput }) else {
                throw Failure.microphoneUnavailable
            }
            return device
        }
        let allowed = inputs.filter { $0.isInput && !excluded.contains($0.uid) }
        if let preferredUID, let preferred = allowed.first(where: { $0.uid == preferredUID }) {
            return preferred
        }
        if let fallback = allowed.first(where: { $0.id == defaultInput }) { return fallback }
        guard let first = allowed.first else { throw Failure.noMicrophone }
        return first
    }
}

/// A fixed allocation avoids Array growth on the audio callback. The lock
/// protects the callback from the UI's small snapshots and final drain.
final class DictationSampleBuffer: @unchecked Sendable {
    static let sampleRate: Double = 16_000

    struct Snapshot: Sendable {
        let sampleCount: Int
        let level: Double
        let reachedLimit: Bool
        let lastBufferAt: TimeInterval?
        let failure: DictationCaptureFailure?
    }

    private let lock = NSLock()
    private let maximumSamples: Int
    private var samples: [Float]
    private var count = 0
    private var level: Double = 0
    private var lastBufferAt: TimeInterval?
    private var failure: DictationCaptureFailure?
    private var closed = false

    init(maximumSamples: Int) {
        precondition(maximumSamples > 0)
        self.maximumSamples = maximumSamples
        samples = [Float](repeating: 0, count: maximumSamples)
    }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(sampleCount: count, level: level, reachedLimit: count >= maximumSamples,
                     lastBufferAt: lastBufferAt, failure: failure)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer, at time: TimeInterval) {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              buffer.format.sampleRate == Self.sampleRate,
              buffer.format.channelCount == 1,
              let channel = buffer.floatChannelData?[0] else {
            lock.withLock { if !closed { failure = .invalidAudio } }
            return
        }
        guard buffer.frameLength > 0 else { return }
        lock.withLock {
            guard !closed, failure == nil, count < maximumSamples else { return }
            let amount = min(Int(buffer.frameLength), maximumSamples - count)
            var peak: Float = 0
            for index in 0..<amount {
                let value = channel[index]
                guard value.isFinite else {
                    failure = .invalidAudio
                    return
                }
                peak = max(peak, abs(value))
            }
            samples.withUnsafeMutableBufferPointer { destination in
                destination.baseAddress!.advanced(by: count).update(from: channel, count: amount)
            }
            count += amount
            level = Double(min(1, peak))
            lastBufferAt = time
        }
    }

    func takeSamples() -> [Float] {
        lock.withLock {
            guard !closed else { return [] }
            closed = true
            samples.removeSubrange(count..<samples.count)
            let result = samples
            samples = []
            return result
        }
    }

    func discard() {
        lock.withLock {
            closed = true
            samples = []
            count = 0
            level = 0
        }
    }
}
