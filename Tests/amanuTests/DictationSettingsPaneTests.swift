import AppKit
import Testing
@testable import amanu

@Suite("Dictation preferences", .serialized)
@MainActor
struct DictationSettingsPaneTests {
    private func control<T: NSView>(_ type: T.Type, _ id: String, in pane: DictationSettingsPane) throws -> T {
        try #require(pane.view.allDescendants.first { $0.identifier?.rawValue == id } as? T)
    }

    private func window(holding pane: DictationSettingsPane, width: CGFloat = 640) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 900))
        window.contentView = container
        container.addSubview(pane.view)
        NSLayoutConstraint.activate([
            pane.view.topAnchor.constraint(equalTo: container.topAnchor),
            pane.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pane.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pane.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        return window
    }

    @Test("An invalid number stays visible without replacing stored preferences", .freshHome)
    func invalidValueDoesNotOverwritePreferences() throws {
        var original = DictationSettings.defaults
        original.maxDurationSeconds = 120
        try DictationSettingsStore.save(original)
        let pane = DictationSettingsPane()
        let field = try control(NSTextField.self, "dictation.max-duration", in: pane)
        field.stringValue = "not a number"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))

        #expect(try DictationSettingsStore.read() == original)
        #expect(field.stringValue == "not a number")
        #expect(field.isEnabled)
        let status = try control(NSTextField.self, "dictation.status", in: pane)
        #expect(!status.stringValue.isEmpty)

        field.stringValue = "240"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        #expect(try DictationSettingsStore.read().maxDurationSeconds == 240)
    }

    @Test("Malformed preferences cannot be overwritten by operating a control", .freshHome)
    func malformedPreferencesRemainRecoverable() throws {
        let path = DictationSettingsStore.path
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("{not-json".utf8)
        try original.write(to: path)
        let pane = DictationSettingsPane()
        let field = try control(NSTextField.self, "dictation.max-duration", in: pane)
        field.stringValue = "240"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))

        #expect(try Data(contentsOf: path) == original)
        #expect(!field.isEnabled)
        #expect(try !control(NSTextField.self, "dictation.status", in: pane).stringValue.isEmpty)
    }

    @Test("Dragging the indicator is reflected and survives editing another preference", .freshHome)
    func retainsNewCustomPosition() throws {
        let pane = DictationSettingsPane()
        var moved = DictationSettings.defaults
        moved.indicatorPlacement = .custom
        moved.indicatorDisplayID = 17
        moved.indicatorPosition = .init(displayID: 17, x: 0.75, y: 0.25)
        try DictationSettingsStore.save(moved)
        let field = try control(NSTextField.self, "dictation.max-duration", in: pane)
        field.stringValue = "180"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))

        let saved = try DictationSettingsStore.read()
        #expect(saved.indicatorPlacement == .custom)
        #expect(saved.indicatorDisplayID == 17)
        #expect(saved.indicatorPosition == moved.indicatorPosition)
        #expect(saved.maxDurationSeconds == 180)
        let position = try control(NSTextField.self, "dictation.custom-position", in: pane)
        #expect(!position.isHidden)
    }

    @Test("The shortcut recorder consumes Command keys locally and resumes global shortcuts", .freshHome)
    func shortcutRecorderConsumesKeyEquivalent() throws {
        let pane = DictationSettingsPane()
        let window = window(holding: pane)
        defer { pane.endShortcutRecording(); window.close() }
        var suspended: [Bool] = []
        pane.onShortcutRecording = { suspended.append($0) }
        let button = try control(NSButton.self, "dictation.shortcut", in: pane)
        button.performClick(nil)
        try #require(window.firstResponder === button)
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "A", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0))

        #expect(button.performKeyEquivalent(with: event))
        let saved = try DictationSettingsStore.read()
        #expect(saved.shortcut.keyCode == 0)
        #expect(saved.shortcut.modifiers == 0x0300)
        #expect(saved.cancelShortcut == .cancel)
        #expect(suspended == [true, false])
        #expect(!button.performKeyEquivalent(with: event))
    }

    @Test("Losing window focus cancels shortcut recording without saving keys", .freshHome)
    func focusLossEndsShortcutRecording() throws {
        let pane = DictationSettingsPane()
        let window = window(holding: pane)
        defer { pane.endShortcutRecording(); window.close() }
        var suspended: [Bool] = []
        pane.onShortcutRecording = { suspended.append($0) }
        let button = try control(NSButton.self, "dictation.shortcut", in: pane)
        button.performClick(nil)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)

        #expect(suspended == [true, false])
        #expect(try DictationSettingsStore.read().shortcut == .start)
        #expect(button.title == DictationShortcutBinding.start.label)
    }

    @Test("Dictation content starts at the top and stays within the minimum window width", .freshHome)
    func minimumWidthLayout() throws {
        let pane = DictationSettingsPane()
        let window = window(holding: pane)
        defer { window.close() }
        let scroll = try #require(pane.view as? NSScrollView)
        let document = try #require(scroll.documentView)
        document.layoutSubtreeIfNeeded()
        let title = try #require(document.allDescendants.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "Dictation" })
        let titleFrame = title.convert(title.bounds, to: document)
        #expect(titleFrame.minY >= 0 && titleFrame.minY <= 30)
        for id in ["dictation.model", "dictation.microphone", "dictation.shortcut", "dictation.max-duration", "dictation.display"] {
            let control = try control(NSControl.self, id, in: pane)
            let frame = control.convert(control.bounds, to: document)
            #expect(frame.minX >= 0)
            #expect(frame.maxX <= document.bounds.width + 0.5)
            #expect(frame.width > 100)
        }
    }
}
