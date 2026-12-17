import AppKit
// The legacy AX option constants are imported as mutable C globals. All access
// stays on the main actor; this import bridges the SDK's missing annotations.
@preconcurrency import ApplicationServices
import Carbon.HIToolbox

@MainActor
final class DictationTextDelivery {
    struct Result: Equatable, Sendable {
        let message: String
        /// True means the paste events were sent; other apps provide no universal receipt.
        let inserted: Bool
        let copied: Bool

        init(message: String, inserted: Bool, copied: Bool = true) {
            self.message = message
            self.inserted = inserted
            self.copied = copied
        }
    }

    struct Target {
        fileprivate let focus: Focus?
    }

    struct Selection: Equatable, Sendable {
        let location: Int
        let length: Int
    }

    struct Field: Equatable, Sendable {
        let editable: Bool
        let secure: Bool
        let selection: Selection?
    }

    fileprivate struct Focus {
        let pid: pid_t
        let element: AXUIElement
        let field: Field
        let terminal: Bool
    }

    /// Tests substitute these boundaries, so they never change the real clipboard,
    /// ask for permission, inspect another app, or send a keyboard event.
    @MainActor
    struct Environment {
        var accessibilityGranted: @MainActor () -> Bool
        var frontmostPID: @MainActor () -> pid_t?
        var focusedElement: @MainActor (pid_t) -> AXUIElement?
        var field: @MainActor (AXUIElement) -> Field
        var terminalApplication: @MainActor (pid_t) -> Bool
        var sameElement: @MainActor (AXUIElement, AXUIElement) -> Bool
        var writeClipboard: @MainActor (String) -> Bool
        var postPaste: @MainActor (pid_t) -> Bool

        static var live: Environment {
            Environment(
                accessibilityGranted: { DictationTextDelivery.accessibilityGranted },
                frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                focusedElement: DictationTextDelivery.focusedElement,
                field: DictationTextDelivery.field,
                terminalApplication: { pid in
                    DictationTextDelivery.isTerminalApplication(
                        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
                },
                sameElement: { CFEqual($0, $1) },
                writeClipboard: { text in
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    return pasteboard.setString(text, forType: .string)
                },
                postPaste: DictationTextDelivery.postPaste)
        }
    }

    private enum InsertionProblem {
        case permission, unavailable, secure, terminal, unsupported, focusChanged, selectionChanged

        var message: String {
            switch self {
            case .permission:
                return localised(
                    "Copied. Allow Accessibility access to insert text automatically.",
                    "Скопировано. Разрешите доступ к Универсальному доступу для автоматической вставки.")
            case .unavailable:
                return localised(
                    "Copied. The original text field is no longer available; paste where you want it.",
                    "Скопировано. Исходное текстовое поле недоступно; вставьте текст в нужное место.")
            case .secure:
                return localised(
                    "Copied. Automatic insertion is disabled in password fields.",
                    "Скопировано. Автоматическая вставка в поля паролей отключена.")
            case .terminal:
                return localised(
                    "Copied. Paste into the terminal yourself so dictation cannot run a command.",
                    "Скопировано. Вставьте текст в терминал вручную, чтобы диктовка не запустила команду.")
            case .unsupported:
                return localised(
                    "Copied. This field does not support safe automatic insertion; paste manually.",
                    "Скопировано. Это поле не поддерживает безопасную автоматическую вставку; вставьте вручную.")
            case .focusChanged:
                return localised(
                    "Copied. The active app or text field changed; paste where you want it.",
                    "Скопировано. Активное приложение или текстовое поле изменилось; вставьте текст в нужное место.")
            case .selectionChanged:
                return localised(
                    "Copied. The cursor or selection moved; paste where you want it.",
                    "Скопировано. Курсор или выделение изменилось; вставьте текст в нужное место.")
            }
        }
    }

    private let environment: Environment

    init(environment: Environment = .live) {
        self.environment = environment
    }

    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    func captureTarget() -> Target { Target(focus: readFocus()) }

    @discardableResult
    func copy(_ text: String) -> Bool { environment.writeClipboard(text) }

    func deliver(_ text: String, mode: DictationOutputMode, target: Target) -> Result {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Result(
                message: localised("No speech to copy.", "Нет речи для копирования."), inserted: false, copied: false)
        }

        // Clipboard access can cross a process boundary. Validate again afterwards
        // so a focus change during that operation cannot paste into another field.
        let initialProblem = mode == .insertAtCursor ? insertionProblem(target) : nil
        guard environment.writeClipboard(text) else {
            return Result(message: localised(
                "Could not copy the text. Try Copy again.",
                "Не удалось скопировать текст. Попробуйте ещё раз."), inserted: false, copied: false)
        }
        guard mode == .insertAtCursor else {
            return Result(message: localised("Copied to clipboard.", "Скопировано в буфер обмена."), inserted: false)
        }
        if let problem = initialProblem ?? insertionProblem(target) {
            return Result(message: problem.message, inserted: false)
        }
        guard let pid = target.focus?.pid, environment.frontmostPID() == pid,
              environment.postPaste(pid) else {
            return Result(message: localised(
                "Copied. The paste could not be sent; paste manually.",
                "Скопировано. Не удалось отправить команду вставки; вставьте вручную."), inserted: false)
        }
        return Result(message: localised(
            "Paste sent. The text is also on the clipboard.",
            "Команда вставки отправлена. Текст также находится в буфере обмена."), inserted: true)
    }

    private func readFocus() -> Focus? {
        guard environment.accessibilityGranted(), let pid = environment.frontmostPID(),
              let element = environment.focusedElement(pid) else { return nil }
        let field = environment.field(element)
        let terminal = environment.terminalApplication(pid)
        guard environment.frontmostPID() == pid else { return nil }
        return Focus(pid: pid, element: element, field: field, terminal: terminal)
    }

    private func insertionProblem(_ target: Target) -> InsertionProblem? {
        guard environment.accessibilityGranted() else { return .permission }
        guard let original = target.focus else { return .unavailable }
        guard !original.field.secure else { return .secure }
        guard !original.terminal else { return .terminal }
        guard original.field.editable, let selection = original.field.selection else { return .unsupported }
        guard let current = readFocus() else { return .unavailable }
        guard !current.field.secure else { return .secure }
        guard !current.terminal else { return .terminal }
        guard original.pid == current.pid,
              environment.sameElement(original.element, current.element) else { return .focusChanged }
        guard current.field.editable, let currentSelection = current.field.selection else { return .unsupported }
        guard selection == currentSelection else { return .selectionChanged }
        return nil
    }

    private static func focusedElement(_ pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let raw = attribute(application, kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        return element
    }

    private static func field(_ element: AXUIElement) -> Field {
        AXUIElementSetMessagingTimeout(element, 0.2)
        let subrole = attribute(element, kAXSubroleAttribute) as? String
        // Neither the value nor the selected text is read; only the selection's
        // numeric range is needed to avoid replacing a selection that has moved.
        if subrole == kAXSecureTextFieldSubrole {
            return Field(editable: false, secure: true, selection: nil)
        }
        let role = attribute(element, kAXRoleAttribute) as? String
        let enabled = attribute(element, kAXEnabledAttribute) as? Bool
        let editableRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
        let editable = role.map(editableRoles.contains) == true && enabled != false
            && (isSettable(element, kAXSelectedTextAttribute) || isSettable(element, kAXValueAttribute))
        return Field(editable: editable, secure: false, selection: selectedRange(element))
    }

    nonisolated static func isTerminalApplication(_ identifier: String?) -> Bool {
        guard let identifier = identifier?.lowercased() else { return false }
        let knownTerminals: Set<String> = [
            "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
            "net.kovidgoyal.kitty", "org.alacritty", "org.wezfurlong.wezterm",
            "co.zeit.hyper", "com.raphaelamorim.rio",
        ]
        return knownTerminals.contains(identifier) || identifier.hasPrefix("dev.warp.warp")
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success
            && settable.boolValue
    }

    private static func selectedRange(_ element: AXUIElement) -> Selection? {
        guard let raw = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        guard AXValueGetType(value) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value, .cfRange, &range), range.location >= 0,
              range.length >= 0, range.location <= Int.max - range.length else { return nil }
        return Selection(location: range.location, length: range.length)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func pasteKey() -> CGKeyCode? {
        // Resolve the Command layer as well as the regular keyboard layout.
        for key in 0..<128 {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: true) else { continue }
            event.flags = .maskCommand
            if NSEvent(cgEvent: event)?.characters(byApplyingModifiers: .command)?.lowercased() == "v" {
                return CGKeyCode(key)
            }
        }
        return nil
    }

    private static func postPaste(_ pid: pid_t) -> Bool {
        guard accessibilityGranted, CGPreflightPostEventAccess(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let key = pasteKey(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        // No Return event is generated. Addressing the checked process also
        // prevents a last-moment app switch from sending Paste to a different app.
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}
