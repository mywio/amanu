import AppKit
import Carbon
import Testing
@testable import amanu

@Suite(.serialized)
struct DictationShortcutTests {
    @Test("Holding a dictation shortcut produces one press and one release")
    func ignoresRepeatedEdges() {
        var state = DictationShortcutState()
        let edges: [DictationShortcutState.Edge] = [
            .release, .press, .press, .press, .release, .release, .press,
        ]
        let emitted = edges.map { state.receive($0) }
        #expect(emitted == [false, true, false, false, true, false, true])
        #expect(state.isPressed)
    }

    @Test("Unregistering a held shortcut clears its edge state")
    func resetAllowsNextPress() {
        var state = DictationShortcutState()
        let firstPress = state.receive(.press)
        #expect(firstPress)
        state.reset()
        #expect(!state.isPressed)
        let orphanRelease = state.receive(.release)
        let nextPress = state.receive(.press)
        #expect(!orphanRelease)
        #expect(nextPress)
    }

    @Test("Start and Cancel share one Carbon handler across independent re-registration")
    @MainActor
    func registersTwoHotKeysWithoutDuplicateHandler() throws {
        _ = NSApplication.shared
        // Not the user's configured shortcut: this test must work while
        // their installed Amanu instance is running and holding its own keys.
        let firstBinding = DictationShortcutBinding(
            keyCode: UInt32(kVK_F17),
            modifiers: UInt32(controlKey | optionKey | cmdKey | shiftKey),
            keyLabel: "F17"
        )
        let secondBinding = DictationShortcutBinding(
            keyCode: UInt32(kVK_F18),
            modifiers: UInt32(controlKey | optionKey | cmdKey | shiftKey),
            keyLabel: "F18"
        )
        let first = DictationShortcut()
        let second = DictationShortcut()
        defer { first.unregister(); second.unregister() }

        try first.register(firstBinding)
        try second.register(secondBinding)  // used to fail with OSStatus -9866

        // Removing one binding must keep the shared handler alive for the
        // other; removing the last must permit installation on a fresh start.
        first.unregister()
        try first.register(firstBinding)
        second.unregister()
        try second.register(secondBinding)
        first.unregister()
        second.unregister()
        try first.register(firstBinding)
        try second.register(secondBinding)
    }

    @Test("A global dictation shortcut cannot consume unmodified typing")
    func validatesModifiers() {
        #expect(DictationShortcut.isValid(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)))
        #expect(DictationShortcut.isValid(keyCode: UInt32(kVK_Escape), modifiers: UInt32(cmdKey | shiftKey)))
        #expect(!DictationShortcut.isValid(keyCode: UInt32(kVK_ANSI_A), modifiers: 0))
        #expect(!DictationShortcut.isValid(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey)))
        #expect(!DictationShortcut.isValid(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | alphaLock)))
        #expect(!DictationShortcut.isValid(keyCode: 128, modifiers: UInt32(controlKey)))
    }
}
