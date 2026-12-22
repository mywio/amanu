import Foundation
import Testing
@testable import amanu

@Test func manualClickLeavesQuarterHourBoundary() {
    var cadence = UpdateCadence()
    let start = Date(timeIntervalSince1970: 0)
    cadence.schedule(15, now: start)
    let firstBoundary = cadence.fire(now: start + 900, paused: false)
    #expect(firstBoundary)
    let manualClick = cadence.fire(now: start + 1320, paused: false)
    #expect(!manualClick)
    #expect(cadence.due == start + 1800)
    let nextBoundary = cadence.fire(now: start + 1800, paused: false)
    #expect(nextBoundary)
    let duplicateTick = cadence.fire(now: start + 1800, paused: false)
    #expect(!duplicateTick)
    let pausedTick = cadence.fire(now: start + 2100, paused: true)
    #expect(!pausedTick)
    let resumedTick = cadence.fire(now: start + 2700, paused: false)
    #expect(!resumedTick)
    #expect(cadence.due == start + 3300)
    cadence.schedule(0, now: start)
    let disabledTick = cadence.fire(now: start + 6000, paused: false)
    #expect(!disabledTick)
}

@MainActor @Test func lateSpeechKeepsItsOwnIdentifier() {
    let sentence = LiveTranscriptState.Entry.speech(.init(
        speaker: .you, text: "hello", startMilliseconds: 100, isProvisional: false))
    let late = LiveTranscriptState.Entry.speech(.init(
        speaker: .them, text: "world", startMilliseconds: 90, isProvisional: true))
    let first = MeetingUpdates.lines([sentence], final: false)
    let scheduled = MeetingUpdates.lines([late, sentence], final: false)
    #expect(first.map(\.id) == scheduled.map(\.id))
    let final = MeetingUpdates.lines([late, sentence], final: true)
    #expect(final.count == 2)
    #expect(final.last?.id == first.first?.id)
}

@MainActor @Test func failedManualUpdateDoesNotConsumeSpeech() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var attempts = 0
    let updates = MeetingUpdates(dir: dir) {
        attempts += 1
        return attempts == 1 ? [] : [LLMBackend(name: "test", model: nil, call: { _, _ in "OK" })]
    }
    updates.schedule(15)
    updates.available = true
    updates.entries = [.speech(.init(speaker: .you, text: "one", startMilliseconds: 0, isProvisional: false))]
    updates.request("Manual")
    updates.request("Manual")
    while updates.busy { await Task.yield() }
    updates.entries.append(.speech(.init(speaker: .them, text: "two", startMilliseconds: 80, isProvisional: false)))
    updates.request("Scheduled")
    updates.request("Final")
    while updates.busy { await Task.yield() }
    let reports = try JSONDecoder().decode([MeetingUpdates.Report].self, from: Data(contentsOf: MeetingUpdates.file(dir)))
    #expect(reports.map(\.kind) == ["Manual", "Scheduled"])
    #expect(reports.last?.lines.count == 2)
    #expect(reports.last?.summary == "OK")
}
