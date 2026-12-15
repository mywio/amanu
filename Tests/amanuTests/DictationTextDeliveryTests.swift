import ApplicationServices
import Testing
@testable import amanu

@MainActor
struct DictationTextDeliveryTests {
    @MainActor
    private final class Fixture {
        var permission = true
        var pid: pid_t? = 42
        var element = AXUIElementCreateApplication(42)
        var field = DictationTextDelivery.Field(
            editable: true, secure: false,
            selection: .init(location: 7, length: 0))
        var clipboard = "previous clipboard contents"
        var clipboardWrites = 0
        var clipboardWorks = true
        var pasteWorks = true
        var terminal = false
        var pastedInto: [pid_t] = []
        var focusReads = 0
        var afterCopy: (() -> Void)?

        func service() -> DictationTextDelivery {
            DictationTextDelivery(environment: .init(
                accessibilityGranted: { self.permission },
                frontmostPID: { self.pid },
                focusedElement: { _ in
                    self.focusReads += 1
                    return self.element
                },
                field: { _ in self.field },
                terminalApplication: { _ in self.terminal },
                sameElement: { CFEqual($0, $1) },
                writeClipboard: { text in
                    guard self.clipboardWorks else { return false }
                    self.clipboardWrites += 1
                    self.clipboard = text
                    self.afterCopy?()
                    return true
                },
                postPaste: { pid in
                    guard self.pasteWorks else { return false }
                    self.pastedInto.append(pid)
                    return true
                }))
        }
    }

    @Test("Clipboard dictation works without Accessibility and never inspects another app")
    func clipboardNeedsNoAccessibility() {
        let fixture = Fixture()
        fixture.permission = false
        let service = fixture.service()
        let target = service.captureTarget()
        let result = service.deliver("A dictated sentence.", mode: .clipboard, target: target)

        #expect(fixture.clipboard == "A dictated sentence.")
        #expect(fixture.focusReads == 0)
        #expect(fixture.pastedInto.isEmpty)
        #expect(!result.inserted)
        #expect(result.message == "Copied to clipboard.")
        #expect(result.copied)
    }

    @Test("Insertion leaves a recoverable copy and only targets the captured app")
    func insertsIntoUnchangedTarget() {
        let fixture = Fixture()
        let service = fixture.service()
        let target = service.captureTarget()
        let result = service.deliver("Keep this text.", mode: .insertAtCursor, target: target)

        #expect(result.inserted)
        #expect(fixture.pastedInto == [42])
        #expect(fixture.clipboard == "Keep this text.")
        #expect(fixture.clipboardWrites == 1)
    }

    @Test("A changed app, field or selection is never an insertion destination", arguments: ["app", "field", "cursor", "selection"])
    func changedTargetFallsBackToClipboard(change: String) {
        let fixture = Fixture()
        let service = fixture.service()
        let target = service.captureTarget()
        switch change {
        case "app": fixture.pid = 43
        case "field": fixture.element = AXUIElementCreateApplication(43)
        case "cursor": fixture.field = .init(editable: true, secure: false, selection: .init(location: 8, length: 0))
        default: fixture.field = .init(editable: true, secure: false, selection: .init(location: 7, length: 3))
        }

        let result = service.deliver("Do not put this elsewhere.", mode: .insertAtCursor, target: target)
        #expect(!result.inserted)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "Do not put this elsewhere.")
    }

    @Test("Focus is rechecked after copying, before sending Paste")
    func clipboardOperationCanChangeFocus() {
        let fixture = Fixture()
        let service = fixture.service()
        let target = service.captureTarget()
        fixture.afterCopy = { [weak fixture] in fixture?.pid = 43 }

        let result = service.deliver("Ready to paste.", mode: .insertAtCursor, target: target)
        #expect(!result.inserted)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "Ready to paste.")
    }

    @Test("Secure, read-only and uninspectable fields only receive a clipboard copy", arguments: ["secure", "read-only", "unknown-selection"])
    func unsupportedFields(change: String) {
        let fixture = Fixture()
        switch change {
        case "secure": fixture.field = .init(editable: true, secure: true, selection: .init(location: 0, length: 0))
        case "read-only": fixture.field = .init(editable: false, secure: false, selection: .init(location: 0, length: 0))
        default: fixture.field = .init(editable: true, secure: false, selection: nil)
        }
        let service = fixture.service()
        let result = service.deliver("Copied safely.", mode: .insertAtCursor, target: service.captureTarget())
        #expect(!result.inserted)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "Copied safely.")
    }

    @Test("Losing Accessibility permission during dictation falls back to copying")
    func permissionRevoked() {
        let fixture = Fixture()
        let service = fixture.service()
        let target = service.captureTarget()
        fixture.permission = false

        let result = service.deliver("Permission changed.", mode: .insertAtCursor, target: target)
        #expect(!result.inserted)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "Permission changed.")
    }

    @Test("Terminal dictation is copied without sending potentially executable text")
    func terminalDoesNotReceivePaste() {
        let fixture = Fixture()
        fixture.terminal = true
        let service = fixture.service()
        let result = service.deliver("first line\nsecond line", mode: .insertAtCursor, target: service.captureTarget())
        #expect(!result.inserted)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "first line\nsecond line")
        #expect(result.message.contains("terminal"))
    }

    @Test("Granting permission later does not silently choose a new target")
    func unavailableOriginalTarget() {
        let fixture = Fixture()
        fixture.permission = false
        let service = fixture.service()
        let target = service.captureTarget()
        fixture.permission = true

        let result = service.deliver("Choose the destination.", mode: .insertAtCursor, target: target)
        #expect(!result.inserted)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "Choose the destination.")
    }

    @Test("A failed clipboard write never sends Paste with old clipboard contents")
    func clipboardFailureDoesNotPasteOldText() {
        let fixture = Fixture()
        let service = fixture.service()
        let target = service.captureTarget()
        fixture.clipboardWorks = false

        let result = service.deliver("New text.", mode: .insertAtCursor, target: target)
        #expect(!result.inserted)
        #expect(!result.copied)
        #expect(fixture.pastedInto.isEmpty)
        #expect(fixture.clipboard == "previous clipboard contents")
        #expect(result.message.contains("Could not copy"))
    }

    @Test("A failed paste keeps the completed transcription on the clipboard")
    func failedPasteRetainsText() {
        let fixture = Fixture()
        fixture.pasteWorks = false
        let service = fixture.service()

        let result = service.deliver("Recover this text.", mode: .insertAtCursor, target: service.captureTarget())
        #expect(!result.inserted)
        #expect(result.copied)
        #expect(fixture.clipboard == "Recover this text.")
        #expect(result.message.contains("paste manually"))
    }

    @Test("An empty transcription does not erase the user's clipboard")
    func emptyTextPreservesClipboard() {
        let fixture = Fixture()
        let service = fixture.service()
        let result = service.deliver(" \n\t", mode: .insertAtCursor, target: service.captureTarget())
        #expect(!result.inserted)
        #expect(fixture.clipboard == "previous clipboard contents")
        #expect(fixture.clipboardWrites == 0)
        #expect(fixture.pastedInto.isEmpty)
    }
}
