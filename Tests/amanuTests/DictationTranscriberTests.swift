import Foundation
import Testing
@testable import amanu

struct DictationTranscriberTests {
    private let speech = [Float](repeating: 0.2, count: 3_200)

    @Test("Dictation passes independent in-memory utterances and ignores meeting cloud settings",
          .freshHome(config: #"{"transcription":{"engine":"openai","local_engine":"whisper","language":"ru"}}"#))
    func localSamplesAndLanguage() async throws {
        let backend = DictationFakeRecognizer()
        let service = DictationTranscriber { _ in backend }
        let before = try contents(of: Home.current.url)
        try await service.prepare(model: .whisperTurbo)
        #expect(try await service.transcribe(samples: speech, model: .whisperTurbo, language: "en") == "result")
        #expect(try await service.transcribe(samples: speech + speech, model: .whisperTurbo, language: "auto") == "result")
        #expect(await backend.sampleCounts == [3_200, 6_400])
        #expect(await backend.languages == ["en", nil])
        #expect(await backend.loads == 1)
        #expect(try contents(of: Home.current.url) == before)
        await service.release()
        #expect(await backend.releases == 1)
    }

    @Test("A late warm-up cannot invalidate foreground speech")
    func warmupDuringDecode() async throws {
        let backend = DictationFakeRecognizer(block: true)
        let service = DictationTranscriber { _ in backend }
        let request = Task { try await service.transcribe(samples: speech, model: .whisperTurbo, language: "auto") }
        await backend.started.wait()
        let warmup = Task { try await service.prepare(model: .whisperTurbo) }
        await Task.yield()
        await backend.finish("retained")
        #expect(try await request.value == "retained")
        try await warmup.value
        await service.release()
    }

    @Test("A cancelled decoder cannot deliver a late transcription")
    func cancellationDiscardsLateResult() async throws {
        let backend = DictationFakeRecognizer(block: true)
        let service = DictationTranscriber { _ in backend }
        let samples = speech
        let request = Task { try await service.transcribe(samples: samples, model: .whisperTurbo, language: "auto") }
        await backend.started.wait()
        request.cancel()
        await backend.finish("stale text")
        await #expect(throws: CancellationError.self) { try await request.value }
        await service.release()
        #expect(await backend.releases == 1)
    }

    @Test("Switching models waits for old inference and releases old weights")
    func modelSwitchWaitsForCancellation() async throws {
        let firstBackend = DictationFakeRecognizer(block: true)
        let nextBackend = DictationFakeRecognizer()
        let nextCreated = DictationTestLatch()
        let service = DictationTranscriber { model in
            if model == .whisperTurbo { return firstBackend }
            nextCreated.signal()
            return nextBackend
        }
        let samples = speech
        let first = Task { try await service.transcribe(samples: samples, model: .whisperTurbo, language: "auto") }
        await firstBackend.started.wait()
        let next = Task { try await service.transcribe(samples: samples, model: .parakeetV3, language: "auto") }
        await nextCreated.wait()
        #expect(await nextBackend.sampleCounts.isEmpty)
        #expect(await firstBackend.releases == 0)
        await firstBackend.finish("old model result")
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await next.value == "result")
        #expect(await firstBackend.releases == 1)
        #expect(await nextBackend.sampleCounts == [3_200])
        await service.release()
    }

    @Test("Model release also prevents an in-flight result from escaping")
    func releaseCancelsResult() async throws {
        let backend = DictationFakeRecognizer(block: true)
        let service = DictationTranscriber { _ in backend }
        let samples = speech
        let request = Task { try await service.transcribe(samples: samples, model: .whisperTurbo, language: "auto") }
        await backend.started.wait()
        // Cancellation belongs to the request, and release waits for its
        // backend to exit even if the backend itself ignores cancellation.
        request.cancel()
        let release = Task { await service.release() }
        await backend.finish("old text")
        await release.value
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(await backend.releases == 1)
    }

    @Test("Silence and invalid samples never start recognition")
    func silenceAndInvalidSamples() async throws {
        let backend = DictationFakeRecognizer()
        let service = DictationTranscriber { _ in backend }
        #expect(try await service.transcribe(samples: [], model: .whisperTurbo, language: "auto").isEmpty)
        #expect(try await service.transcribe(samples: [Float](repeating: 0, count: 3_200),
                                            model: .whisperTurbo, language: "auto").isEmpty)
        await #expect(throws: DictationTranscriber.Failure.invalidAudio) {
            try await service.transcribe(samples: [.nan], model: .whisperTurbo, language: "auto")
        }
        #expect(await backend.loads == 0)
        #expect(await backend.sampleCounts.isEmpty)
    }

    @Test("English-only and Russian-only models reject incompatible explicit languages")
    func modelLanguageValidation() throws {
        try DictationTranscriber.validate(language: "en", for: .parakeetV2)
        try DictationTranscriber.validate(language: "ru", for: .gigaamV3)
        try DictationTranscriber.validate(language: nil, for: .parakeetV3)
        #expect(throws: DictationTranscriber.Failure.unsupportedLanguage("ru")) {
            try DictationTranscriber.validate(language: "ru", for: .parakeetV2)
        }
        #expect(throws: DictationTranscriber.Failure.unsupportedLanguage("en")) {
            try DictationTranscriber.validate(language: "en", for: .gigaamV3)
        }
        #expect(DictationTranscriber.normalizedLanguage(" AUTO ") == nil)
        #expect(DictationTranscriber.normalizedLanguage("en-ZA") == "en")
    }

    private func contents(of root: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
    }
}

private actor DictationFakeRecognizer: DictationRecognitionBackend {
    let started = DictationTestLatch()
    private let block: Bool
    private var prepared = false
    private var pending: CheckedContinuation<String, Never>?
    private(set) var sampleCounts: [Int] = []
    private(set) var languages: [String?] = []
    private(set) var loads = 0
    private(set) var releases = 0

    init(block: Bool = false) { self.block = block }

    func prepare() async throws {
        if !prepared { loads += 1 }
        prepared = true
    }

    func transcribe(samples: [Float], language: String?) async throws -> String {
        sampleCounts.append(samples.count)
        languages.append(language)
        guard block else { return "  result \n" }
        return await withCheckedContinuation { continuation in
            pending = continuation
            started.signal()
        }
    }

    func finish(_ text: String) {
        pending?.resume(returning: text)
        pending = nil
    }

    func release() async { releases += 1; prepared = false }
}

private final class DictationTestLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let pending = lock.withLock {
            signalled = true
            let pending = waiters
            waiters = []
            return pending
        }
        for continuation in pending { continuation.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if signalled { continuation.resume() }
                else { waiters.append(continuation) }
            }
        }
    }
}
