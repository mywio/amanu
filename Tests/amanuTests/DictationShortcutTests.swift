import Carbon
import Testing
@testable import amanu

struct DictationShortcutTests {
    @Test("Holding a dictation shortcut produces one press and one release")
    func ignoresRepeatedEdges() {
        var state = DictationShortcutState()
        #expect(!state.receive(.release))
        #expect(state.receive(.press))
        #expect(!state.receive(.press))
        #expect(!state.receive(.press))
        #expect(state.receive(.release))
        #expect(!state.receive(.release))
        #expect(state.receive(.press))
    }

    @Test("Unregistering a held shortcut clears its edge state")
    func resetAllowsNextPress() {
        var state = DictationShortcutState()
        #expect(state.receive(.press))
        state.reset()
        #expect(!state.isPressed)
        #expect(!state.receive(.release))
        #expect(state.receive(.press))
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
