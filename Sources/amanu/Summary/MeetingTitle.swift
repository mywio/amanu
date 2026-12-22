import Foundation

enum MeetingTitle {
    enum Mode: Int { case off, suggest, automatic }
    static let key = "finalSummaryTitleMode"
    static var mode: Mode {
        Mode(rawValue: UserDefaults.standard.object(forKey: key) as? Int ?? 1) ?? .suggest
    }
    static let instruction = """

    First output one line <meeting-title>Short specific title</meeting-title> in the summary language.
    Use at most 90 characters and avoid unconfirmed conclusions. Then follow the requested summary format.
    """

    static func split(_ response: String) -> (title: String?, body: String) {
        let raw = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let open = "<meeting-title>", close = "</meeting-title>"
        guard raw.hasPrefix(open), let end = raw.range(of: close) else { return (nil, raw) }
        let title = raw[..<end.lowerBound].dropFirst(open.count).trimmingCharacters(in: .whitespaces)
        let body = raw[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "<>"))
        guard (1...90).contains(title.count), title.rangeOfCharacter(from: invalid) == nil,
              !body.contains(open) else { return (nil, body) }
        return (title, body)
    }

    static func apply(_ title: String?, mode: Mode, in dir: URL) throws {
        guard mode != .off else { return }
        try SessionState.modify(dir) { meta in
            meta["suggested_title"] = title
            guard let title, mode == .automatic, meta["title_source"] as? String == "placeholder",
                  meta["title"] == nil, (meta["calendar"] as? [String: Any])?["title"] == nil else { return }
            change(&meta, to: title, source: "generated")
        }
    }

    static func change(_ meta: inout [String: Any], to title: String?, source: String = "manual") {
        meta["previous_title"] = meta["title"] ?? (meta["calendar"] as? [String: Any])?["title"] ?? ""
        meta["title"] = title
        meta["title_source"] = source
        meta.removeValue(forKey: "suggested_title")
    }
}
