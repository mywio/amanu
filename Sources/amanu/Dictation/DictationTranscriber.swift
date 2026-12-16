import FluidAudio
import Foundation

/// Recognition takes PCM, never a recording path. Implementations may fetch
/// model weights, but no implementation here has a cloud recognition route.
protocol DictationRecognitionBackend: Actor {
    func prepare() async throws
    func transcribe(samples: [Float], language: String?) async throws -> String
    func release() async
}

actor DictationTranscriber {
    enum Failure: Error, LocalizedError, Equatable {
        case unsupportedHardware
        case unsupportedLanguage(String)
        case invalidAudio

        var errorDescription: String? {
            switch self {
            case .unsupportedHardware:
                return localised("Parakeet needs Apple Silicon. Choose Whisper for this Mac.",
                                 "Parakeet требует Apple Silicon. Выберите Whisper для этого Mac.")
            case .unsupportedLanguage(let language):
                return localised("The selected dictation model does not support language \(language).",
                                 "Выбранная модель диктовки не поддерживает язык \(language).")
            case .invalidAudio:
                return localised("The dictation audio buffer is invalid.",
                                 "Аудиобуфер диктовки повреждён.")
            }
        }
    }

    typealias Factory = @Sendable (DictationModel) throws -> any DictationRecognitionBackend
    private let factory: Factory
    private var cachedModel: DictationModel?
    private var cachedBackend: (any DictationRecognitionBackend)?
    private var operation: Task<String, Error>?
    private var generation: UInt64 = 0

    init(factory: @escaping Factory = DictationTranscriber.makeBackend) {
        self.factory = factory
    }

    func prepare(model: DictationModel) async throws {
        try Task.checkCancellation()
        if cachedModel == model, let operation {
            _ = try await operation.value
            try Task.checkCancellation()
            return
        }
        _ = try await run(model: model, samples: nil, language: nil)
    }

    func transcribe(samples: [Float], model: DictationModel, language: String) async throws -> String {
        try Task.checkCancellation()
        guard !samples.isEmpty else { return "" }
        guard samples.count <= Int(Int32.max), samples.allSatisfy(\.isFinite) else {
            throw Failure.invalidAudio
        }
        // Clicks shorter than a tenth of a second and digital silence do not
        // contain useful dictation. Avoid asking a language model to invent
        // text for an empty microphone stream.
        guard samples.count >= 1_600, samples.contains(where: { abs($0) > Float.ulpOfOne }) else {
            return ""
        }
        let selectedLanguage = Self.normalizedLanguage(language)
        try Self.validate(language: selectedLanguage, for: model)
        return try await run(model: model, samples: samples, language: selectedLanguage)
    }

    /// Wait for native work to acknowledge cancellation before freeing its
    /// weights. A later request queues behind that release rather than racing
    /// a still-running decoder or delivering an old request's text.
    func release() async {
        generation &+= 1
        let request = generation
        let previous = operation
        previous?.cancel()
        let backend = cachedBackend
        cachedBackend = nil
        cachedModel = nil
        let cleanup = Task<String, Error> {
            if let previous { _ = await previous.result }
            if let backend { await backend.release() }
            return ""
        }
        operation = cleanup
        _ = await cleanup.result
        if generation == request { operation = nil }
    }

    private func run(model: DictationModel, samples: [Float]?, language: String?) async throws -> String {
        try Task.checkCancellation()
        let replacing = cachedModel != model
        let backend: any DictationRecognitionBackend
        if !replacing, let cachedBackend {
            backend = cachedBackend
        } else {
            backend = try factory(model)
        }
        let oldBackend = replacing ? cachedBackend : nil
        let previous = operation
        // A warm-up for the *same* model may be preparing the weights when
        // recording stops. Do not cancel it: queue decoding behind it and
        // reuse the initialized backend. Actual model switches still cancel
        // stale work and wait for cleanup before loading new weights.
        if replacing { previous?.cancel() }
        generation &+= 1
        let request = generation
        cachedBackend = backend
        cachedModel = model

        let work = Task<String, Error> {
            if let previous { _ = await previous.result }
            // Cleanup must run even when this queued request was cancelled;
            // otherwise a rapid model switch can strand the earlier weights.
            if let oldBackend { await oldBackend.release() }
            try Task.checkCancellation()
            try await backend.prepare()
            try Task.checkCancellation()
            guard let samples else { return "" }
            let text = try await backend.transcribe(samples: samples, language: language)
            try Task.checkCancellation()
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        operation = work
        defer { if generation == request { operation = nil } }
        let text = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        try Task.checkCancellation()
        guard generation == request else { throw CancellationError() }
        return text
    }

    nonisolated static func normalizedLanguage(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty, value != "auto" else { return nil }
        return value.replacingOccurrences(of: "_", with: "-")
            .split(separator: "-").first.map(String.init)
    }

    nonisolated static func validate(language: String?, for model: DictationModel) throws {
        guard let language else { return }
        let supported: Bool
        switch model {
        case .parakeetV2: supported = language == "en"
        case .parakeetV3: supported = Language(rawValue: language) != nil
        case .whisperTurbo: supported = WhisperEngine.supportsLanguage(language)
        case .gigaamV3: supported = language == "ru"
        }
        guard supported else { throw Failure.unsupportedLanguage(language) }
    }

    nonisolated static func makeBackend(model: DictationModel) throws -> any DictationRecognitionBackend {
        switch model {
        case .parakeetV3, .parakeetV2:
            guard Platform.supportsLocalModels else { throw Failure.unsupportedHardware }
            return DictationParakeetBackend(version: model == .parakeetV2 ? .v2 : .v3)
        case .whisperTurbo:
            return DictationWhisperBackend()
        case .gigaamV3:
            return DictationGigaAMBackend()
        }
    }
}

private actor DictationParakeetBackend: DictationRecognitionBackend {
    private let version: AsrModelVersion
    private var manager: AsrManager?

    init(version: AsrModelVersion) { self.version = version }

    func prepare() async throws {
        guard manager == nil else { return }
        let models = try await AsrModels.downloadAndLoad(version: version)
        try Task.checkCancellation()
        let manager = AsrManager()
        try await manager.loadModels(models)
        self.manager = manager
    }

    func transcribe(samples: [Float], language: String?) async throws -> String {
        guard let manager else { throw ParakeetEngine.EngineError.notPrepared }
        try Task.checkCancellation()
        // This state is deliberately per utterance; retaining it would leak
        // a preceding dictation's linguistic context into the next one.
        var state = try TdtDecoderState()
        let hint = version == .v3 ? language.flatMap(Language.init(rawValue:)) : nil
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: 16_000)
        var input = samples
        if input.count < minimum { input += repeatElement(Float.zero, count: minimum - input.count) }
        let result = try await manager.transcribe(input, decoderState: &state, language: hint)
        try Task.checkCancellation()
        return result.text
    }

    func release() async {
        if let manager { await manager.cleanup() }
        manager = nil
    }
}

private actor DictationWhisperBackend: DictationRecognitionBackend {
    private let engine = WhisperEngine(expectedLanguages: [])
    private var prepared = false

    func prepare() async throws {
        guard !prepared else { return }
        try await engine.prepare()
        prepared = true
    }

    func transcribe(samples: [Float], language: String?) async throws -> String {
        try await engine.transcribe(samples: samples, language: language)
    }

    func release() async {
        await engine.release()
        prepared = false
    }
}

private actor DictationGigaAMBackend: DictationRecognitionBackend {
    private let engine = GigaAMEngine()
    private var prepared = false

    func prepare() async throws {
        guard !prepared else { return }
        try await engine.prepare()
        prepared = true
    }

    func transcribe(samples: [Float], language: String?) async throws -> String {
        try await engine.transcribe(samples: samples)
    }

    func release() async {
        await engine.release()
        prepared = false
    }
}
