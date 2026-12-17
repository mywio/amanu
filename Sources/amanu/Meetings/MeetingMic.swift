import Foundation

/// The recorder only treats a positive reading of the local unmute/mute control
/// as evidence. Losing the window, language match or permission is a third state.
enum MeetingMicState: String, Codable, Sendable {
    case unverified, muted, unmuted

    static func recordingStatus(_ state: Self?, recording: Bool, micTrackMuted: Bool) -> String? {
        guard recording else { return nil }
        if micTrackMuted { return localised("Mic muted in Amanu", "Микрофон выключен в amanu") }
        return state?.status ?? localised("Mic recorded independently", "Микрофон записывается отдельно")
    }

    var status: String {
        switch self {
        case .muted: localised("Meeting mic muted", "Микрофон встречи выключен")
        case .unmuted: localised("Meeting mic on", "Микрофон встречи включён")
        case .unverified: localised("Mic withheld · mute state unavailable", "Микрофон не записывается · состояние неизвестно")
        }
    }
}

struct MeetingMicInterval: Codable, Equatable, Sendable {
    let start_ms: Int
    let end_ms: Int
    let state: MeetingMicState

    var marker: String {
        state == .muted ? "Meeting microphone muted" : "Meeting microphone state unavailable · local audio withheld"
    }
}

enum MeetingClient: String, Sendable {
    case teams, meet, slack

    static func web(_ url: URL?) -> MeetingClient? {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return nil }
        switch host {
        case "meet.google.com": return .meet
        case "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft": return .teams
        case "app.slack.com": return .slack
        default: return host.hasSuffix(".slack.com") ? .slack : nil
        }
    }

    static func native(_ bundle: String) -> MeetingClient? {
        switch bundle {
        case "com.microsoft.teams", "com.microsoft.teams2": return .teams
        case "com.tinyspeck.slackmacgap": return .slack
        default: return nil
        }
    }

    /// Only local microphone actions. Bare "Mute" is also used on roster rows
    /// and media players, so it needs the meeting mic identifier or shortcut.
    func micState(label: String, identifier: String) -> MeetingMicState? {
        let value = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let action = value.components(separatedBy: " (").first ?? value
        let verb: String
        switch action {
        case "выключить микрофон", "отключить микрофон", "turn off microphone", "turn off your microphone": return .unmuted
        case "включить микрофон", "turn on microphone", "turn on your microphone": return .muted
        default:
            if action == "mute" || action.hasPrefix("mute ") { verb = "mute" }
            else if action == "unmute" || action.hasPrefix("unmute ") { verb = "unmute" }
            else { return nil }
        }
        let target = String(action.dropFirst(verb.count))
        let explicitMic = [" mic", " microphone", " your mic", " your microphone",
                           " my mic", " my microphone", " myself", " yourself"].contains(target)
        let micID = ["microphone-button", "toggle-mute", "huddle_mic_button"].contains(identifier.lowercased())
        let shortcut = ["⌘", "command", "cmd", "ctrl"].contains { value.contains($0) }
            && (value.hasSuffix("m)") || value.hasSuffix("d)") || value.hasSuffix("a)"))
        guard explicitMic || (target.isEmpty && (micID || shortcut)) else { return nil }
        return verb == "mute" ? .unmuted : .muted
    }

    func isLeaveControl(_ label: String) -> Bool {
        let action = label.lowercased().components(separatedBy: " (")[0]
        switch self {
        case .meet: return ["покинуть звонок", "завершить звонок", "выйти из встречи", "leave call", "leave the call"].contains(action)
        case .teams: return ["покинуть", "выйти", "завершить звонок", "leave", "leave call", "leave meeting", "hang up"].contains(action)
        case .slack: return ["покинуть аудиоканал", "выйти из аудиоканала", "leave huddle", "leave this huddle", "leave the huddle"].contains(action)
        }
    }
}
