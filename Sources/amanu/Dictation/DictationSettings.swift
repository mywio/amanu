import Foundation

enum DictationModel: String, Codable, CaseIterable, Sendable {
    case whisperTurbo = "whisper-turbo"
    case parakeetV3 = "parakeet-v3"
    case parakeetV2 = "parakeet-v2"
    case gigaamV3 = "gigaam-v3"

    var label: String {
        switch self {
        case .whisperTurbo: return "Whisper large-v3-turbo · multilingual"
        case .parakeetV3: return "Parakeet v3 · multilingual · Apple Silicon"
        case .parakeetV2: return "Parakeet v2 · English · Apple Silicon"
        case .gigaamV3: return "GigaAM v3 · Russian"
        }
    }

    var isSupported: Bool {
        switch self {
        case .parakeetV2, .parakeetV3: return Platform.supportsLocalModels
        case .whisperTurbo, .gigaamV3: return true
        }
    }
}

enum DictationOutputMode: String, Codable, CaseIterable, Sendable {
    case clipboard
    case insertAtCursor
}

enum DictationShortcutMode: String, Codable, CaseIterable, Sendable {
    case toggle
    case hold
}

enum DictationIndicatorPlacement: String, Codable, CaseIterable, Sendable {
    case topLeft, topCenter, topRight
    case middleLeft, center, middleRight
    case bottomLeft, bottomCenter, bottomRight
    case custom

    var label: String {
        switch self {
        case .topLeft: return localised("Top left", "Сверху слева")
        case .topCenter: return localised("Top centre", "Сверху по центру")
        case .topRight: return localised("Top right", "Сверху справа")
        case .middleLeft: return localised("Middle left", "Посередине слева")
        case .center: return localised("Centre", "По центру")
        case .middleRight: return localised("Middle right", "Посередине справа")
        case .bottomLeft: return localised("Bottom left", "Снизу слева")
        case .bottomCenter: return localised("Bottom centre", "Снизу по центру")
        case .bottomRight: return localised("Bottom right", "Снизу справа")
        case .custom: return localised("Custom · drag to position", "Своя позиция · перетащите")
        }
    }
}

/// Carbon key codes belong to this platform adapter. The Windows client uses
/// its native key codes while exposing the same shortcut and output choices.
struct DictationShortcutBinding: Codable, Equatable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32
    var keyLabel: String

    static let start = Self(keyCode: 49, modifiers: 0x1800, keyLabel: "Space")
    static let cancel = Self(keyCode: 53, modifiers: 0x1800, keyLabel: "Escape")

    var label: String {
        let symbols: [(UInt32, String)] = [(0x1000, "⌃"), (0x0800, "⌥"), (0x0200, "⇧"), (0x0100, "⌘")]
        return symbols.filter { modifiers & $0.0 != 0 }.map(\.1).joined() + keyLabel
    }

    var isValid: Bool {
        keyCode <= 127 && !keyLabel.isEmpty && keyLabel.count <= 32
            && modifiers & ~UInt32(0x1B00) == 0
            && modifiers & 0x1900 != 0
    }

    func matches(_ other: Self) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }
}

struct DictationIndicatorPosition: Codable, Equatable, Sendable {
    var displayID: UInt32?
    /// Fractions of the usable travel area, measured from the bottom left.
    var x: Double = 0.5
    var y: Double = 0.9
}

/// User-facing defaults live here once. Recognition sample formats and OS key
/// identifiers are protocol requirements, rather than user preferences.
struct DictationSettings: Codable, Equatable, Sendable {
    var enabled = false
    /// Prepare the chosen local model while Amanu is idle, before the first
    /// shortcut press. Capture never waits for this work; decoding can finish
    /// preparation after the user stops speaking if necessary.
    var prepareModelInBackground = true
    var model: DictationModel = .whisperTurbo
    var language = "auto"
    var microphoneUID: String?
    var shortcut: DictationShortcutBinding = .start
    var cancelShortcut: DictationShortcutBinding = .cancel
    var shortcutMode: DictationShortcutMode = .toggle
    var outputMode: DictationOutputMode = .clipboard
    var maxDurationSeconds: Double = 300
    var maxBufferMB: Double = 64
    var modelIdleSeconds: Double = 120
    var indicatorPlacement: DictationIndicatorPlacement = .topCenter
    /// nil follows the display under the pointer when dictation begins.
    var indicatorDisplayID: UInt32?
    var indicatorPosition = DictationIndicatorPosition()
    var indicatorMargin: Double = 24
    var indicatorOpacity: Double = 0.95
    var indicatorScale: Double = 1
    var showTimer = true
    var showLevelMeter = true
    var audioCuesEnabled = true
    var cueVolume: Double = 0.3
    var startSound = "Tink"
    var stopSound = "Pop"
    var resultDisplaySeconds: Double = 3

    static let defaults = Self()
    static let sounds = ["Tink", "Pop", "Glass", "Ping", "Purr", "Submarine"]
    static let sampleRate = 16_000

    struct Invalid: Error, CustomStringConvertible {
        let description: String
    }

    func validated() throws -> Self {
        func number(_ value: Double, _ range: ClosedRange<Double>, _ name: String) throws {
            guard value.isFinite, range.contains(value) else {
                throw Invalid(description: "\(name) must be between \(range.lowerBound) and \(range.upperBound).")
            }
        }
        try number(maxDurationSeconds, 1...3_600, "Maximum duration (seconds)")
        try number(maxBufferMB, 1...512, "Audio buffer (MB)")
        try number(modelIdleSeconds, 0...3_600, "Model idle time (seconds)")
        try number(indicatorMargin, 0...200, "Indicator margin")
        try number(indicatorOpacity, 0.25...1, "Indicator opacity")
        try number(indicatorScale, 0.75...2, "Indicator size")
        try number(indicatorPosition.x, 0...1, "Horizontal indicator position")
        try number(indicatorPosition.y, 0...1, "Vertical indicator position")
        try number(cueVolume, 0...1, "Sound volume")
        try number(resultDisplaySeconds, 0.5...30, "Result display time (seconds)")
        guard shortcut.isValid, cancelShortcut.isValid else {
            throw Invalid(description: "Choose a key with Control, Option or Command for each shortcut.")
        }
        guard !shortcut.matches(cancelShortcut) else {
            throw Invalid(description: "The dictation and cancel shortcuts must be different.")
        }
        guard Self.sounds.contains(startSound), Self.sounds.contains(stopSound) else {
            throw Invalid(description: "Choose a listed start and stop sound.")
        }
        let code = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard code == "auto" || code.isEmpty
                || (code.count >= 2 && code.count <= 3 && code.utf8.allSatisfy { (97...122).contains($0) }) else {
            throw Invalid(description: "Use auto or a language code such as en, de or fr.")
        }
        var value = self
        value.language = code.isEmpty ? "auto" : code
        if value.microphoneUID?.isEmpty == true { value.microphoneUID = nil }
        return value
    }

    var maximumAudioSamples: Int {
        let duration = maxDurationSeconds.isFinite ? maxDurationSeconds : Self.defaults.maxDurationSeconds
        let memory = maxBufferMB.isFinite ? maxBufferMB : Self.defaults.maxBufferMB
        return max(1, Int(min(max(1, min(3_600, duration)) * Double(Self.sampleRate),
                              max(1, min(512, memory)) * 1_000_000 / 4).rounded(.down)))
    }

    var effectiveDurationSeconds: Double { Double(maximumAudioSamples) / Double(Self.sampleRate) }
}

/// A separate preferences file lets dictation stay independent of meeting
/// transcription, including its cloud selection and audio retention policy.
enum DictationSettingsStore {
    static var path: URL { Home.current.configDirectory.appendingPathComponent("dictation.json") }

    static func read(from url: URL? = nil) throws -> DictationSettings {
        let url = url ?? path
        guard FileManager.default.fileExists(atPath: url.path) else { return .defaults }
        let data = try Data(contentsOf: url)
        guard let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DictationSettings.Invalid(description: "Dictation settings must be a JSON object.")
        }
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(DictationSettings.defaults))
            as! [String: Any]
        let merged = merge(defaults, stored)
        return try JSONDecoder().decode(DictationSettings.self,
            from: JSONSerialization.data(withJSONObject: merged)).validated()
    }

    static func load(from url: URL? = nil) -> DictationSettings {
        // Invalid settings must never register a shortcut or start a capture
        // with a configuration the person did not choose.
        (try? read(from: url)) ?? .defaults
    }

    static func save(_ settings: DictationSettings, to url: URL? = nil) throws {
        let url = url ?? path
        let settings = try settings.validated()
        // Preserve an unreadable file for repair instead of erasing it when
        // someone changes an unrelated control in the settings window.
        if FileManager.default.fileExists(atPath: url.path) { _ = try read(from: url) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(settings).write(to: url, options: .atomic)
        NotificationCenter.default.post(name: .dictationSettingsChanged, object: nil)
    }

    private static func merge(_ defaults: [String: Any], _ stored: [String: Any]) -> [String: Any] {
        defaults.merging(stored) { original, incoming in
            if let a = original as? [String: Any], let b = incoming as? [String: Any] { return merge(a, b) }
            return incoming
        }
    }
}

extension Notification.Name {
    static let dictationSettingsChanged = Notification.Name("amanu.dictation.settings-changed")
}
