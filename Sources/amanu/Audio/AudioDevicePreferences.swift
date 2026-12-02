import Foundation

/// MyWio's hardware routing policy. UIDs, unlike Core Audio object IDs,
/// survive unplug/replug and application restarts. Exclusion is local to
/// MyWio; it does not disable a device for other macOS applications.
enum AudioDevicePreferences {
    private static let preferredInputKey = "mywio.audio.preferredInputUID"
    private static let excludedInputKey = "mywio.audio.excludedInputUIDs"
    private static let monitorOutputKey = "mywio.audio.monitorOutputUID"
    private static let excludedOutputKey = "mywio.audio.excludedOutputUIDs"

    static func preferredInputUID(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: preferredInputKey)
    }

    static func setPreferredInput(_ uid: String?, defaults: UserDefaults = .standard) {
        guard let uid, !uid.isEmpty,
              !excludedInputs(defaults: defaults).contains(uid)
        else {
            defaults.removeObject(forKey: preferredInputKey)
            NotificationCenter.default.post(name: .mywioAudioDevicePreferencesChanged, object: nil)
            return
        }
        defaults.set(uid, forKey: preferredInputKey)
        NotificationCenter.default.post(name: .mywioAudioDevicePreferencesChanged, object: nil)
    }

    static func excludedInputs(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: excludedInputKey) ?? [])
    }

    static func excludesInput(_ uid: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let uid else { return false }
        return excludedInputs(defaults: defaults).contains(uid)
    }

    static func setInputExcluded(_ uid: String, _ excluded: Bool, defaults: UserDefaults = .standard) {
        var blocked = excludedInputs(defaults: defaults)
        if excluded {
            blocked.insert(uid)
            if preferredInputUID(defaults: defaults) == uid {
                defaults.removeObject(forKey: preferredInputKey)
            }
        } else {
            blocked.remove(uid)
        }
        defaults.set(blocked.sorted(), forKey: excludedInputKey)
        NotificationCenter.default.post(name: .mywioAudioDevicePreferencesChanged, object: nil)
    }

    static func monitorOutputUID(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: monitorOutputKey)
    }

    static func setMonitorOutput(_ uid: String?, defaults: UserDefaults = .standard) {
        guard let uid, !uid.isEmpty, !excludesOutput(uid, defaults: defaults) else {
            defaults.removeObject(forKey: monitorOutputKey)
            return
        }
        defaults.set(uid, forKey: monitorOutputKey)
    }

    static func excludedOutputs(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: excludedOutputKey) ?? [])
    }

    static func excludesOutput(_ uid: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let uid else { return false }
        return excludedOutputs(defaults: defaults).contains(uid)
    }

    static func setOutputExcluded(_ uid: String, _ excluded: Bool, defaults: UserDefaults = .standard) {
        var blocked = excludedOutputs(defaults: defaults)
        if excluded {
            blocked.insert(uid)
            if monitorOutputUID(defaults: defaults) == uid {
                defaults.removeObject(forKey: monitorOutputKey)
            }
        } else {
            blocked.remove(uid)
        }
        defaults.set(blocked.sorted(), forKey: excludedOutputKey)
    }
}

extension Notification.Name {
    static let mywioAudioDevicePreferencesChanged =
        Notification.Name("mywio.audio.device-preferences-changed")
}
