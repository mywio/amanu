import AppKit
import Carbon
import Foundation

/// Carbon delivers registered shortcuts without observing unrelated keyboard input.
@MainActor
final class DictationShortcut {
    enum Failure: LocalizedError {
        case invalidBinding
        case handler(OSStatus)
        case registration(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidBinding:
                return localised(
                    "Choose a key with Command, Control or Option for the dictation shortcut.",
                    "Выберите клавишу с Command, Control или Option для диктовки.")
            case .handler(let status):
                return localised(
                    "The dictation shortcut could not start (\(status)).",
                    "Не удалось включить сочетание клавиш для диктовки (\(status)).")
            case .registration(let status):
                return localised(
                    "The dictation shortcut could not be registered (\(status)). It may be in use by macOS or another app; choose a different shortcut.",
                    "Не удалось зарегистрировать сочетание клавиш для диктовки (\(status)). Возможно, его использует macOS или другое приложение; выберите другое сочетание.")
            }
        }
    }

    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    private var releaseWatch: Task<Void, Never>?
    private var keyCode: CGKeyCode = 0
    private var registrationID: UInt32?
    private var state = DictationShortcutState()
    private static var nextID: UInt32 = 1
    private static var registrations: [UInt32: Registration] = [:]
    // Carbon refuses a second InstallEventHandler with the same callback and
    // event types on the application target (eventHandlerAlreadyInstalledErr,
    // OSStatus -9866). Start/Stop and Cancel share one handler.
    private static var eventHandler: EventHandlerRef?

    private final class Registration {
        weak var owner: DictationShortcut?
        let hotKey: EventHotKeyRef
        init(owner: DictationShortcut, hotKey: EventHotKeyRef) {
            self.owner = owner
            self.hotKey = hotKey
        }
    }

    init() {}

    deinit {
        // The registry owns Carbon's references, not this instance. Cleanup can
        // therefore return to the main actor without retaining a dying object.
        if let id = registrationID {
            Task { @MainActor in Self.removeRegistration(id) }
        }
    }

    func register(_ shortcut: DictationShortcutBinding) throws {
        guard Self.isValid(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) else {
            throw Failure.invalidBinding
        }
        unregister()

        // Install a single process-wide listener even when both shortcuts
        // are enabled, or when a preference edit re-registers either one.
        try Self.installHandlerIfNeeded()
        let id = Self.nextIdentifier()
        var hotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: dictationHotKeySignature, id: id)
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, hotKeyID,
            GetApplicationEventTarget(), 0, &hotKey)
        guard status == noErr, let hotKey else {
            // Do not remove the handler while the other shortcut is active.
            Self.removeHandlerIfUnused()
            throw Failure.registration(status)
        }

        Self.registrations[id] = Registration(owner: self, hotKey: hotKey)
        keyCode = CGKeyCode(shortcut.keyCode)
        registrationID = id
    }

    func unregister() {
        releaseWatch?.cancel()
        let wasPressed = state.isPressed
        if let id = registrationID { Self.removeRegistration(id) }
        registrationID = nil
        state.reset()
        // Changing or disabling a held shortcut prevents Carbon from delivering
        // its eventual release. Finish that edge here so push-to-talk cannot stick.
        if wasPressed { onRelease?() }
    }

    nonisolated static func isValid(keyCode: UInt32, modifiers: UInt32) -> Bool {
        let allowed = UInt32(cmdKey | controlKey | optionKey | shiftKey)
        let required = UInt32(cmdKey | controlKey | optionKey)
        return keyCode <= 127 && modifiers & ~allowed == 0 && modifiers & required != 0
    }

    fileprivate static func receive(id: UInt32, kind: UInt32) {
        guard let owner = registrations[id]?.owner, owner.registrationID == id else { return }
        let edge: DictationShortcutState.Edge
        switch kind {
        case UInt32(kEventHotKeyPressed): edge = .press
        case UInt32(kEventHotKeyReleased): edge = .release
        default: return
        }
        guard owner.state.receive(edge) else { return }
        switch edge {
        case .press:
            owner.releaseWatch = Task { [weak owner] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard let owner, owner.registrationID == id, owner.state.isPressed else { return }
                    if !CGEventSource.keyState(.combinedSessionState, key: owner.keyCode) {
                        receive(id: id, kind: UInt32(kEventHotKeyReleased))
                        return
                    }
                }
            }
            owner.onPress?()
        case .release:
            owner.releaseWatch?.cancel()
            owner.onRelease?()
        }
    }

    private static func installHandlerIfNeeded() throws {
        guard eventHandler == nil else { return }
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(), dictationHotKeyHandler,
            eventTypes.count, &eventTypes, nil, &handler)
        guard status == noErr, let handler else { throw Failure.handler(status) }
        eventHandler = handler
    }

    private static func removeHandlerIfUnused() {
        guard registrations.isEmpty, let handler = eventHandler else { return }
        eventHandler = nil
        RemoveEventHandler(handler)
    }

    private static func nextIdentifier() -> UInt32 {
        while registrations[nextID] != nil || nextID == 0 { nextID &+= 1 }
        let id = nextID
        nextID &+= 1
        return id
    }

    private static func removeRegistration(_ id: UInt32) {
        guard let registration = registrations.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(registration.hotKey)
        removeHandlerIfUnused()
    }
}

/// Repeated key-down events must not toggle recording again or start a second capture.
struct DictationShortcutState: Sendable {
    enum Edge { case press, release }
    private(set) var isPressed = false

    mutating func receive(_ edge: Edge) -> Bool {
        switch edge {
        case .press:
            guard !isPressed else { return false }
            isPressed = true
        case .release:
            guard isPressed else { return false }
            isPressed = false
        }
        return true
    }

    mutating func reset() { isPressed = false }
}

private let dictationHotKeySignature: OSType = 0x616D6463

private func dictationHotKeyHandler(
    _: EventHandlerCallRef?, event: EventRef?, _: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    guard status == noErr, hotKeyID.signature == dictationHotKeySignature else {
        return OSStatus(eventNotHandledErr)
    }
    let id = hotKeyID.id
    let kind = GetEventKind(event)
    guard kind == UInt32(kEventHotKeyPressed) || kind == UInt32(kEventHotKeyReleased) else {
        return OSStatus(eventNotHandledErr)
    }
    // Only integers cross from the C callback. The registry and callbacks are
    // always read on the main actor, including after a shortcut is unregistered.
    DispatchQueue.main.async { DictationShortcut.receive(id: id, kind: kind) }
    return noErr
}
