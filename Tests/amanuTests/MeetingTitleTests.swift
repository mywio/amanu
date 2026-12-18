import Foundation
import Testing
@testable import amanu

@Test func titleEnvelopePreservesCustomMarkdown() {
    let body = "# Decisions\n- One"
    for title in ["", "a\nb", String(repeating: "a", count: 91)] {
        let result = MeetingTitle.split("<meeting-title>\(title)</meeting-title>\n" + body)
        #expect(result.title == nil)
        #expect(result.body == body)
    }
    #expect(MeetingTitle.split(body).body == body)
    #expect(MeetingTitle.split("<meeting-title>Incident</meeting-title>\n" + body).title == "Incident")
}

@Test func titleCommitChecksLatestMetadata() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("{}".utf8).write(to: dir.appendingPathComponent("meta.json"))
    try MeetingTitle.apply("Old", mode: .automatic, in: dir)
    #expect(SessionState.value(dir, "title") == nil)
    try SessionState.amend(dir, with: ["title_source": "placeholder"])
    try MeetingTitle.apply("First", mode: .suggest, in: dir)
    #expect(SessionState.value(dir, "title") == nil)
    try MeetingTitle.apply("First", mode: .automatic, in: dir)
    #expect(SessionState.value(dir, "title") as? String == "First")
    try SessionState.modify(dir) { MeetingTitle.change(&$0, to: "Typed") }
    try MeetingTitle.apply("Late", mode: .automatic, in: dir)
    #expect(SessionState.value(dir, "title") as? String == "Typed")
    #expect(SessionState.value(dir, "previous_title") as? String == "First")
}
