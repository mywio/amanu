import Foundation

/// Attendance belongs to the recording, including people who never spoke.
enum MeetingParticipants {
    private static let file = "participants.json"

    static func read(from dir: URL) throws -> [String] {
        do {
            let data = try Data(contentsOf: dir.appendingPathComponent(file))
            return try JSONDecoder().decode([String].self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            // Older recordings store names entered by hand against a voice label.
            let manual = SpeakerNames.read(from: dir)?.manual ?? [:]
            var names: [String] = []
            for label in manual.keys.sorted() {
                if let name = manual[label]?.name { append(name, to: &names) }
            }
            return names
        }
    }

    enum Edit {
        case add(String)
        case remove(String)
    }

    @discardableResult
    static func apply(_ edit: Edit, in dir: URL) throws -> [String] {
        try SessionLock.withLock(dir) {
            var names = try read(from: dir)
            switch edit {
            case .add(let input):
                guard append(input, to: &names) else { return names }
            case .remove(let name):
                guard let index = names.firstIndex(of: name) else { return names }
                names.remove(at: index)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            try encoder.encode(names).write(to: dir.appendingPathComponent(file), options: .atomic)
            return names
        }
    }

    @discardableResult
    private static func append(_ input: String, to names: inout [String]) -> Bool {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        else { return false }
        names.append(name)
        return true
    }
}
