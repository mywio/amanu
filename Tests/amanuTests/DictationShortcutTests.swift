import Carbon
import Testing
@testable import amanu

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
