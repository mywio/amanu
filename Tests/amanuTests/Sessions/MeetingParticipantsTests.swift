import AppKit
import Testing
@testable import amanu

@Suite(.freshHome(config: "{}"))
struct MeetingParticipantsTests {
    @Test("Attendance carries over manual names independently of calendar invites and speaker attribution")
    func manualNames() throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("meeting")
        try SessionState.amend(dir, with: ["calendar": ["attendees": ["Invited only"]]])
        try SpeakerNames(speakers: [
            "me": .init(name: "Alex", source: .manual),
            "them A": .init(name: "Guessed", source: .model),
        ]).write(to: dir)
        let speakers = dir.appendingPathComponent(SpeakerNames.file)
        let before = try Data(contentsOf: speakers)
        #expect(try MeetingParticipants.read(from: dir) == ["Alex"])
        try MeetingParticipants.apply(.add("  María, Jr.  "), in: dir)
        try MeetingParticipants.apply(.add("MARÍA, JR."), in: dir)
        try MeetingParticipants.apply(.add("  "), in: dir)
        #expect(try MeetingParticipants.read(from: dir) == ["Alex", "María, Jr."])
        try MeetingParticipants.apply(.remove("Alex"), in: dir)
        try MeetingParticipants.apply(.remove("María, Jr."), in: dir)
        #expect(try MeetingParticipants.read(from: dir).isEmpty)
        #expect(try Data(contentsOf: speakers) == before)
        #expect(SessionState.read(dir)?["calendar"] as? [String: [String]] == ["attendees": ["Invited only"]])
    }

    @Test("An unreadable list survives a failed edit")
    func invalidList() throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("meeting")
        let file = dir.appendingPathComponent("participants.json")
        let invalid = Data("{}".utf8)
        try invalid.write(to: file)
        #expect(throws: (any Error).self) { try MeetingParticipants.apply(.add("Alex"), in: dir) }
        #expect(try Data(contentsOf: file) == invalid)
    }

    @Test("The Recordings controls add and remove multiple people before transcription")
    @MainActor func editWithoutTranscript() throws {
        _ = NSApplication.shared
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let first = try recordings.session("z-first")
        let second = try recordings.session("a-second")
        let window = RecordingsWindow(root: recordings.root)
        let views = try #require(window.view).allDescendants
        let meetings = try #require(views.compactMap { $0 as? NSTableView }.first { $0.tableColumns.count == 5 })
        let tabs = try #require(views.compactMap { $0 as? NSTabView }.first)
        tabs.selectTabViewItem(withIdentifier: "participants")
        let pane = try #require(tabs.selectedTabViewItem?.view).allDescendants
        let field = try #require(pane.first { $0.identifier?.rawValue == "participant-name" } as? NSTextField)
        let add = try #require(pane.first { $0.identifier?.rawValue == "add-participant" } as? NSButton)
        let remove = try #require(pane.first { $0.identifier?.rawValue == "remove-participant" } as? NSButton)
        let list = try #require(pane.compactMap { $0 as? NSTableView }.first)
        for name in ["Alex", "Busi"] {
            field.stringValue = name
            add.performClick(nil)
        }
        #expect(list.numberOfRows == 2)
        #expect(try MeetingParticipants.read(from: first) == ["Alex", "Busi"])
        list.selectRowIndexes([0], byExtendingSelection: false)
        remove.performClick(nil)
        #expect(try MeetingParticipants.read(from: first) == ["Busi"])
        meetings.selectRowIndexes([1], byExtendingSelection: false)
        #expect(list.numberOfRows == 0)
        field.stringValue = "Chen"
        field.sendAction(field.action, to: field.target)
        #expect(try MeetingParticipants.read(from: second) == ["Chen"])
        meetings.selectRowIndexes([0], byExtendingSelection: false)
        #expect(list.numberOfRows == 1)
        #expect(try MeetingParticipants.read(from: first) == ["Busi"])
        withExtendedLifetime(window) {}
    }
}
