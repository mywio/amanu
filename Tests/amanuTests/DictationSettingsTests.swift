import Foundation
import Testing
@testable import amanu

@Suite(.freshHome)
struct DictationSettingsTests {
    @Test("Reading defaults does not enable dictation or create a settings file")
    func defaultsAreOptIn() throws {
        let settings = try DictationSettingsStore.read()
        #expect(settings == .defaults)
        #expect(!settings.enabled)
        #expect(settings.prepareModelInBackground)
        #expect(settings.outputMode == .clipboard)
        #expect(settings.model == .whisperTurbo)
        #expect(!FileManager.default.fileExists(atPath: DictationSettingsStore.path.path))
    }

    @Test("Dictation settings round-trip independently of meeting transcription")
    func roundTrip() throws {
        try Home.current.writeConfig(["transcription": ["engine": "openai", "language": "ru"]])
        let meetingConfig = Home.current.configText
        var settings = DictationSettings.defaults
        settings.enabled = true
        settings.prepareModelInBackground = false
        settings.model = .parakeetV2
        settings.language = "  EN  "
        settings.microphoneUID = "working-mic"
        settings.outputMode = .insertAtCursor
        settings.shortcutMode = .hold
        settings.maxDurationSeconds = 120
        settings.maxBufferMB = 8
        settings.modelIdleSeconds = 0
        settings.indicatorPlacement = .custom
        settings.indicatorDisplayID = 42
        settings.indicatorPosition = .init(displayID: 42, x: 0.2, y: 0.8)
        settings.indicatorScale = 1.5
        settings.showTimer = false
        settings.audioCuesEnabled = false
        settings.resultDisplaySeconds = 7
        try DictationSettingsStore.save(settings)
        #expect(try DictationSettingsStore.read() == settings.validated())
        #expect(Home.current.configText == meetingConfig)
        #expect(DictationSettingsStore.path.deletingLastPathComponent() == Home.current.configDirectory)
    }

    @Test("Older partial settings acquire new defaults without losing nested choices")
    func partialSettingsMigration() throws {
        try write([
            "enabled": true,
            "maxBufferMB": 8,
            "shortcut": ["keyCode": 40, "keyLabel": "K"],
            "indicatorPlacement": "custom",
            "indicatorPosition": ["displayID": 19, "x": 0.25],
        ])
        let settings = try DictationSettingsStore.read()
        #expect(settings.enabled)
        #expect(settings.prepareModelInBackground)
        #expect(settings.maxBufferMB == 8)
        #expect(settings.model == DictationSettings.defaults.model)
        #expect(settings.shortcut.keyCode == 40)
        #expect(settings.shortcut.keyLabel == "K")
        #expect(settings.shortcut.modifiers == DictationSettings.defaults.shortcut.modifiers)
        #expect(settings.indicatorPosition.displayID == 19)
        #expect(settings.indicatorPosition.x == 0.25)
        #expect(settings.indicatorPosition.y == DictationSettings.defaults.indicatorPosition.y)
        #expect(settings.resultDisplaySeconds == DictationSettings.defaults.resultDisplaySeconds)
    }

    @Test("Malformed stored settings are surfaced and preserved during a save")
    func malformedSettingsArePreserved() throws {
        let url = DictationSettingsStore.path
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let broken = Data("{\"enabled\":true,\"model\":\"missing-model\"}".utf8)
        try broken.write(to: url)
        #expect(throws: (any Error).self) { try DictationSettingsStore.read() }
        #expect(throws: (any Error).self) { try DictationSettingsStore.save(.defaults) }
        #expect(try Data(contentsOf: url) == broken)
        #expect(!DictationSettingsStore.load().enabled)
    }

    @Test("Duration and RAM limits constrain the same PCM buffer")
    func sampleLimitUsesBothBounds() throws {
        var settings = DictationSettings.defaults
        settings.maxDurationSeconds = 1
        settings.maxBufferMB = 1
        #expect(try settings.validated().maximumAudioSamples == 16_000)
        settings.maxDurationSeconds = 300
        #expect(try settings.validated().maximumAudioSamples == 250_000)
        #expect(settings.effectiveDurationSeconds == 15.625)
        settings.maxDurationSeconds = 3_600
        settings.maxBufferMB = 512
        #expect(try settings.validated().maximumAudioSamples == 57_600_000)
    }

    @Test("Invalid numeric settings cannot reach capture or indicator placement")
    func invalidBounds() {
        let invalid: [(WritableKeyPath<DictationSettings, Double>, Double)] = [
            (\.maxDurationSeconds, 0), (\.maxDurationSeconds, 3_601),
            (\.maxDurationSeconds, .nan), (\.maxBufferMB, .infinity),
            (\.maxBufferMB, 0), (\.maxBufferMB, 513),
            (\.modelIdleSeconds, -1), (\.modelIdleSeconds, 3_601),
            (\.indicatorMargin, -1), (\.indicatorOpacity, 0),
            (\.indicatorScale, 4), (\.cueVolume, 2),
            (\.resultDisplaySeconds, 0),
        ]
        for (keyPath, value) in invalid {
            var settings = DictationSettings.defaults
            settings[keyPath: keyPath] = value
            #expect(throws: DictationSettings.Invalid.self) { try settings.validated() }
        }
        var settings = DictationSettings.defaults
        settings.indicatorPosition.x = .nan
        #expect(throws: DictationSettings.Invalid.self) { try settings.validated() }
        settings.indicatorPosition.x = 0.5
        settings.indicatorPosition.y = 2
        #expect(throws: DictationSettings.Invalid.self) { try settings.validated() }
    }

    @Test("Conflicting shortcuts and unsupported stored sound choices are rejected")
    func invalidControls() {
        var settings = DictationSettings.defaults
        settings.cancelShortcut = settings.shortcut
        #expect(throws: DictationSettings.Invalid.self) { try settings.validated() }
        settings = .defaults
        settings.shortcut.modifiers = 0x0200
        #expect(throws: DictationSettings.Invalid.self) { try settings.validated() }
        settings = .defaults
        settings.startSound = "missing-sound"
        #expect(throws: DictationSettings.Invalid.self) { try settings.validated() }
    }

    private func write(_ values: [String: Any]) throws {
        let url = DictationSettingsStore.path
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: values).write(to: url)
    }
}
