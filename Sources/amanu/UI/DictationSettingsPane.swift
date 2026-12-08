import AppKit

/// Dictation preferences stay separate from meeting recording and transcription.
@MainActor
final class DictationSettingsPane: NSObject, NSTextFieldDelegate {
    let view: NSView
    var onPrepare: (() -> Void)?
    var onPreview: (() -> Void)?
    var onStart: (() -> Void)?
    var onShortcutRecording: ((Bool) -> Void)?

    private let form = FlippedStackView()
    private let preferencesURL: URL
    private let model = NSPopUpButton()
    private let microphone = NSPopUpButton()
    private let output = NSPopUpButton()
    private let shortcutMode = NSPopUpButton()
    private let placement = NSPopUpButton()
    private let display = NSPopUpButton()
    private let startSound = NSPopUpButton()
    private let stopSound = NSPopUpButton()
    private let language = NSTextField()
    private let startShortcut = ShortcutButton()
    private let cancelShortcut = ShortcutButton()
    private let position = NSTextField(wrappingLabelWithString: "")
    private let access = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let statusRow = NSStackView()
    private let prepare = NSButton()
    private let preview = NSButton()
    private let test = NSButton()
    private let reveal = NSButton()
    private var controls: [NSControl] = []
    private var numbers: [(field: NSTextField, key: WritableKeyPath<DictationSettings, Double>)] = []
    private var switches: [(button: NSButton, key: WritableKeyPath<DictationSettings, Bool>)] = []
    private var settings = DictationSettings.defaults
    private var startBinding = DictationShortcutBinding.start
    private var cancelBinding = DictationShortcutBinding.cancel
    private var recordingButton: ShortcutButton?
    private var shortcutObservers: [Observation] = []
    private var preferenceObserver: Observation?
    private var activationObserver: Observation?
    private var busy = false
    private var readable = true
    private var invalidEntry = false
    private var saving = false
    private var externalStatus = ""

    private final class Observation {
        let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }

    private final class ShortcutButton: NSButton {
        var recording = false
        var onKey: ((NSEvent) -> Void)?
        var onResign: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            if recording { onKey?(event) }
            else { super.keyDown(with: event) }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording, window?.firstResponder === self else {
                return super.performKeyEquivalent(with: event)
            }
            // Command-key combinations normally reach the app menu before
            // keyDown. A recorder must consume them while it owns focus.
            onKey?(event)
            return true
        }
        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted && recording { onResign?() }
            return accepted
        }
    }

    override init() {
        preferencesURL = DictationSettingsStore.path
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 20
        form.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 24, right: 20)
        form.setContentHuggingPriority(.required, for: .vertical)
        view = SetupLayout.scroller(around: form)
        super.init()
        build()
        preferenceObserver = Observation(NotificationCenter.default.addObserver(
            forName: .dictationSettingsChanged, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } })
        activationObserver = Observation(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.updateAccessStatus() } })
        reload()
    }

    func reload() {
        guard !saving, recordingButton == nil else { return }
        do {
            settings = try DictationSettingsStore.read(from: preferencesURL)
            readable = true
            invalidEntry = false
            reveal.isHidden = true
            populate(settings)
            renderStatus(externalStatus)
        } catch {
            readable = false
            // An unreadable file must not become a screenful of defaults that
            // can overwrite the person's choices with the next control change.
            reveal.isHidden = false
            showError(localised("Could not read dictation preferences: ", "Не удалось прочитать настройки диктовки: ") + describe(error))
        }
        refreshAvailability()
    }

    func showStatus(_ text: String, busy: Bool) {
        externalStatus = text
        self.busy = busy
        if busy { endShortcutRecording() }
        if readable && !invalidEntry { renderStatus(text) }
        refreshAvailability()
    }

    func endShortcutRecording() {
        guard let button = recordingButton else { return }
        recordingButton = nil
        button.recording = false
        button.title = button === startShortcut ? startBinding.label : cancelBinding.label
        shortcutObservers.removeAll()
        onShortcutRecording?(false)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              field === language || numbers.contains(where: { $0.field === field }) else { return }
        _ = saveControls()
    }

    private func build() {
        let title = NSTextField(labelWithString: localised("Dictation", "Диктовка"))
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        add(SetupLayout.group([
            title,
            note(localised(
                "Speak, stop, and copy or insert the transcription. Speech is processed on this computer.",
                "Говорите, остановитесь и скопируйте или вставьте текст. Речь обрабатывается на этом компьютере.")),
        ], spacing: 6))

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        status.font = .systemFont(ofSize: 12)
        status.maximumNumberOfLines = 0
        status.identifier = .init("dictation.status")
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 8
        statusRow.addArrangedSubview(progress)
        statusRow.addArrangedSubview(status)
        statusRow.isHidden = true
        add(statusRow)

        for popup in [model, microphone, output, shortcutMode, placement, display, startSound, stopSound] {
            popup.target = self
            popup.action = #selector(changed(_:))
            popup.cell?.lineBreakMode = .byTruncatingTail
            controls.append(popup)
        }
        model.identifier = .init("dictation.model")
        microphone.identifier = .init("dictation.microphone")
        output.identifier = .init("dictation.output")
        shortcutMode.identifier = .init("dictation.shortcut-mode")
        placement.identifier = .init("dictation.placement")
        display.identifier = .init("dictation.display")
        startSound.identifier = .init("dictation.start-sound")
        stopSound.identifier = .init("dictation.stop-sound")
        setItems(model, DictationModel.allCases.map { ($0.label, $0.rawValue, $0.isSupported) })
        setItems(output, [
            (localised("Copy to clipboard", "Копировать в буфер"), DictationOutputMode.clipboard.rawValue, true),
            (localised("Insert at cursor", "Вставлять у курсора"), DictationOutputMode.insertAtCursor.rawValue, true),
        ])
        setItems(shortcutMode, [
            (localised("Press to start / stop", "Нажатие — начало / конец"), DictationShortcutMode.toggle.rawValue, true),
            (localised("Hold to talk", "Удерживать для диктовки"), DictationShortcutMode.hold.rawValue, true),
        ])
        setItems(placement, DictationIndicatorPlacement.allCases.map { ($0.label, $0.rawValue, true) })
        for popup in [startSound, stopSound] {
            setItems(popup, DictationSettings.sounds.map { ($0, $0, true) })
        }
        language.placeholderString = "auto"
        configure(language, id: "dictation.language")
        language.setAccessibilityHelp(localised("Auto, or a language code such as en, de or fr.", "Auto или код языка, например en, de или fr."))

        button(prepare, localised("Prepare model", "Подготовить модель"), #selector(prepareClicked))
        button(test, localised("Test dictation", "Проверить диктовку"), #selector(testClicked))
        prepare.identifier = .init("dictation.prepare")
        test.identifier = .init("dictation.test")
        let refresh = NSButton(title: localised("Refresh microphones", "Обновить микрофоны"), target: self, action: #selector(refreshMicrophones))
        refresh.bezelStyle = .rounded
        add(section(localised("Speech recognition", "Распознавание речи"), [
            toggle(localised("Enable dictation", "Включить диктовку"), id: "dictation.enabled", key: \.enabled),
            toggle(localised("Prepare model in background", "Готовить модель в фоне"),
                   id: "dictation.background-prepare", key: \.prepareModelInBackground),
            note(localised("Start speaking while recognition loads. When enabled, Amanu also warms the model after launch or model changes.",
                           "Начинайте говорить, пока модель загружается. Amanu также готовит модель после запуска или смены модели.")),
            row(localised("Local model", "Локальная модель"), control: model),
            row(localised("Language", "Язык"), control: language),
            note(localised("Use auto, or a language code such as en, de or fr.", "Укажите auto или код языка, например en, de или fr.")),
            row(localised("Microphone", "Микрофон"), control: microphone),
            actionRow([refresh]),
            actionRow([prepare, test]),
        ]))

        for (button, id) in [(startShortcut, "dictation.shortcut"), (cancelShortcut, "dictation.cancel-shortcut")] {
            button.identifier = .init(id)
            button.bezelStyle = .rounded
            button.target = self
            button.action = #selector(recordShortcut(_:))
            button.onKey = { [weak self] event in self?.acceptShortcut(event) }
            button.onResign = { [weak self] in self?.endShortcutRecording() }
            controls.append(button)
        }
        let requestAccess = NSButton(title: localised("Allow Accessibility", "Разрешить доступ"), target: self, action: #selector(requestAccessClicked))
        requestAccess.bezelStyle = .rounded
        requestAccess.identifier = .init("dictation.access")
        access.font = .systemFont(ofSize: 12)
        access.textColor = .secondaryLabelColor
        add(section(localised("Shortcuts and text", "Клавиши и текст"), [
            row(localised("Dictation shortcut", "Клавиши диктовки"), control: startShortcut),
            row(localised("Cancel shortcut", "Клавиши отмены"), control: cancelShortcut),
            row(localised("Shortcut behaviour", "Действие клавиш"), control: shortcutMode),
            note(localised("Click a shortcut, then press your new keys. Escape cancels the change.", "Нажмите сочетание и введите новые клавиши. Escape отменяет изменение.")),
            row(localised("Text output", "Вывод текста"), control: output),
            note(localised(
                "Automatic insertion needs Accessibility access. If the app, field or cursor changes, the text stays on the clipboard.",
                "Для вставки нужен Универсальный доступ. Если приложение, поле или курсор изменились, текст останется в буфере.")),
            actionRow([requestAccess, access]),
        ]))

        add(section(localised("Capture and memory", "Запись и память"), [
            number(localised("Maximum duration · seconds", "Макс. длительность · секунды"), id: "dictation.max-duration", key: \.maxDurationSeconds, hint: "1–3600"),
            number(localised("Audio buffer · MB", "Буфер звука · МБ"), id: "dictation.max-buffer", key: \.maxBufferMB, hint: "1–512"),
            number(localised("Unload idle model · seconds", "Выгрузка модели · секунды"), id: "dictation.model-idle", key: \.modelIdleSeconds, hint: "0–3600"),
            note(localised(
                "Dictation ends at the first duration or buffer limit. Set model idle time to 0 to unload after every transcription.",
                "Диктовка заканчивается при первом лимите времени или буфера. При времени простоя 0 модель выгружается после каждой расшифровки.")),
        ]))

        button(preview, localised("Preview and move indicator", "Показать и переместить"), #selector(previewClicked))
        preview.identifier = .init("dictation.preview")
        position.identifier = .init("dictation.custom-position")
        position.font = .systemFont(ofSize: 12)
        position.textColor = .secondaryLabelColor
        position.maximumNumberOfLines = 0
        add(section(localised("Recording indicator", "Индикатор записи"), [
            row(localised("Position", "Положение"), control: placement),
            row(localised("Display", "Экран"), control: display),
            position,
            actionRow([preview]),
            note(localised("Preview the indicator, then drag it to choose a custom position.", "Покажите индикатор и перетащите его в нужное место.")),
            number(localised("Edge margin · points", "Отступ от края · пункты"), id: "dictation.margin", key: \.indicatorMargin, hint: "0–200"),
            number(localised("Opacity", "Непрозрачность"), id: "dictation.opacity", key: \.indicatorOpacity, hint: "0.25–1"),
            number(localised("Size", "Размер"), id: "dictation.scale", key: \.indicatorScale, hint: "0.75–2"),
            toggle(localised("Show timer", "Показывать таймер"), id: "dictation.timer", key: \.showTimer),
            toggle(localised("Show microphone level", "Показывать уровень звука"), id: "dictation.meter", key: \.showLevelMeter),
            number(localised("Show result · seconds", "Показывать результат · секунды"), id: "dictation.result-duration", key: \.resultDisplaySeconds, hint: "0.5–30"),
        ]))

        add(section(localised("Sounds", "Звуки"), [
            toggle(localised("Play start and stop sounds", "Звуки начала и конца"), id: "dictation.audio-cues", key: \.audioCuesEnabled),
            row(localised("Start sound", "Звук начала"), control: startSound),
            row(localised("Stop sound", "Звук конца"), control: stopSound),
            number(localised("Volume", "Громкость"), id: "dictation.cue-volume", key: \.cueVolume, hint: "0–1"),
        ]))

        button(reveal, localised("Show preferences file", "Показать файл настроек"), #selector(revealClicked))
        reveal.isHidden = true
        add(reveal)
    }

    private func populate(_ value: DictationSettings) {
        for item in switches { item.button.state = value[keyPath: item.key] ? .on : .off }
        for item in numbers { item.field.stringValue = String(format: "%g", value[keyPath: item.key]) }
        language.stringValue = value.language
        choose(model, value.model.rawValue)
        populateMicrophones(selected: value.microphoneUID)
        choose(output, value.outputMode.rawValue)
        choose(shortcutMode, value.shortcutMode.rawValue)
        choose(placement, value.indicatorPlacement.rawValue)
        populateDisplays(selected: value.indicatorDisplayID)
        choose(startSound, value.startSound)
        choose(stopSound, value.stopSound)
        startBinding = value.shortcut
        cancelBinding = value.cancelShortcut
        startShortcut.title = startBinding.label
        cancelShortcut.title = cancelBinding.label
        position.stringValue = localised(
            "Custom position: \(Int(value.indicatorPosition.x * 100))% from left, \(Int(value.indicatorPosition.y * 100))% from bottom.",
            "Своя позиция: \(Int(value.indicatorPosition.x * 100))% слева, \(Int(value.indicatorPosition.y * 100))% снизу.")
        position.isHidden = value.indicatorPlacement != .custom
        updateAccessStatus()
    }

    private func populateMicrophones(selected: String?) {
        let devices = AudioDevices.all().filter { $0.isInput && !AudioDevicePreferences.excludesInput($0.uid) }
        var items = [(localised("Follow audio routing", "Следовать маршрутизации звука"), "", true)]
        items += devices.map { ($0.name, $0.uid, true) }
        if let selected, !devices.contains(where: { $0.uid == selected }) {
            items.append((localised("Unavailable or excluded microphone", "Микрофон недоступен или исключён"), selected, false))
        }
        setItems(microphone, items)
        choose(microphone, selected ?? "")
    }

    private func populateDisplays(selected: UInt32?) {
        var items = [(localised("Follow pointer", "Экран под указателем"), "", true)]
        for screen in NSScreen.screens {
            if let id = DictationIndicator.displayID(screen) { items.append((screen.localizedName, String(id), true)) }
        }
        if let selected, !items.contains(where: { $0.1 == String(selected) }) {
            items.append((localised("Disconnected display", "Отключённый экран"), String(selected), false))
        }
        setItems(display, items)
        choose(display, selected.map(String.init) ?? "")
    }

    @discardableResult
    private func saveControls() -> Bool {
        guard readable, !saving else { return false }
        saving = true
        defer { saving = false }
        do {
            // Dragging the indicator can update its position while this pane is
            // open. Start from the newest preferences and retain that position.
            let previous = try DictationSettingsStore.read(from: preferencesURL)
            var next = previous
            for item in switches { next[keyPath: item.key] = item.button.state == .on }
            for item in numbers {
                guard let value = Double(item.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), value.isFinite else {
                    throw DictationSettings.Invalid(description: localised("Enter a valid number for ", "Введите число для ") + (item.field.accessibilityLabel() ?? ""))
                }
                next[keyPath: item.key] = value
            }
            guard let chosenModel = DictationModel(rawValue: value(model)),
                  let chosenOutput = DictationOutputMode(rawValue: value(output)),
                  let chosenMode = DictationShortcutMode(rawValue: value(shortcutMode)),
                  let chosenPlacement = DictationIndicatorPlacement(rawValue: value(placement)) else {
                throw DictationSettings.Invalid(description: localised("Choose a listed option.", "Выберите вариант из списка."))
            }
            next.model = chosenModel
            next.language = language.stringValue
            next.microphoneUID = value(microphone).isEmpty ? nil : value(microphone)
            next.outputMode = chosenOutput
            next.shortcutMode = chosenMode
            next.shortcut = startBinding
            next.cancelShortcut = cancelBinding
            next.indicatorPlacement = chosenPlacement
            next.indicatorDisplayID = UInt32(value(display))
            if previous.indicatorDisplayID != nil && next.indicatorDisplayID == nil {
                next.indicatorPosition.displayID = nil
            }
            next.startSound = value(startSound)
            next.stopSound = value(stopSound)
            next = try next.validated()
            if next != previous { try DictationSettingsStore.save(next, to: preferencesURL) }
            settings = next
            invalidEntry = false
            position.isHidden = next.indicatorPlacement != .custom
            renderStatus(externalStatus)
            refreshAvailability()
            return true
        } catch {
            invalidEntry = true
            showError(describe(error))
            refreshAvailability()
            return false
        }
    }

    private func commitPendingEdits() -> Bool {
        view.window?.makeFirstResponder(nil)
        return saveControls()
    }

    @objc private func changed(_ sender: NSControl) { _ = saveControls() }
    @objc private func prepareClicked() { if commitPendingEdits() { onPrepare?() } }
    @objc private func previewClicked() { if commitPendingEdits() { onPreview?() } }
    @objc private func testClicked() { if commitPendingEdits() { onStart?() } }
    @objc private func refreshMicrophones() { populateMicrophones(selected: value(microphone).isEmpty ? nil : value(microphone)) }
    @objc private func requestAccessClicked() {
        endShortcutRecording()
        DictationTextDelivery.requestAccessibility()
        updateAccessStatus()
    }
    @objc private func revealClicked() { NSWorkspace.shared.activateFileViewerSelecting([preferencesURL]) }

    @objc private func recordShortcut(_ sender: ShortcutButton) {
        if recordingButton === sender { endShortcutRecording(); return }
        endShortcutRecording()
        guard !busy, readable, let window = view.window else { return }
        recordingButton = sender
        sender.recording = true
        sender.title = localised("Press your shortcut…", "Нажмите сочетание…")
        onShortcutRecording?(true)
        guard window.makeFirstResponder(sender) else { endShortcutRecording(); return }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.endShortcutRecording() }
            }
            shortcutObservers.append(Observation(token))
        }
    }

    private func acceptShortcut(_ event: NSEvent) {
        guard let button = recordingButton, !event.isARepeat else { return }
        let modifiers = Self.carbonModifiers(event.modifierFlags)
        if event.keyCode == 53 && modifiers == 0 { endShortcutRecording(); return }
        let binding = DictationShortcutBinding(keyCode: UInt32(event.keyCode), modifiers: modifiers, keyLabel: Self.keyLabel(event))
        guard binding.isValid else {
            showError(localised("Use Command, Control or Option with a key. Escape cancels.", "Используйте Command, Control или Option вместе с клавишей. Escape — отмена."))
            return
        }
        let other = button === startShortcut ? cancelBinding : startBinding
        guard !binding.matches(other) else {
            showError(localised("Dictation and Cancel need different shortcuts. Try another combination.", "Для диктовки и отмены нужны разные сочетания. Выберите другое."))
            return
        }
        let original = button === startShortcut ? startBinding : cancelBinding
        if button === startShortcut { startBinding = binding } else { cancelBinding = binding }
        if saveControls() { endShortcutRecording() }
        else {
            if button === startShortcut { startBinding = original } else { cancelBinding = original }
        }
    }

    private static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.command) { value |= 0x0100 }
        if flags.contains(.shift) { value |= 0x0200 }
        if flags.contains(.option) { value |= 0x0800 }
        if flags.contains(.control) { value |= 0x1000 }
        return value
    }

    private static func keyLabel(_ event: NSEvent) -> String {
        let names: [UInt16: String] = [
            36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 53: "Escape", 117: "Forward Delete",
            123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
            106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        ]
        if let name = names[event.keyCode] { return name }
        if let text = event.charactersIgnoringModifiers?.uppercased(), !text.isEmpty,
           text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) { return text }
        return "Key \(event.keyCode)"
    }

    private func updateAccessStatus() {
        access.stringValue = DictationTextDelivery.accessibilityGranted
            ? localised("Access granted", "Доступ разрешён")
            : localised("Needed for automatic insertion", "Нужен для автоматической вставки")
    }

    private func refreshAvailability() {
        for control in controls { control.isEnabled = readable && !busy }
        let supported = DictationModel(rawValue: value(model))?.isSupported == true
        prepare.isEnabled = readable && !busy && !invalidEntry && supported
        preview.isEnabled = readable && !busy && !invalidEntry
        test.isEnabled = readable && !busy && !invalidEntry && supported && settings.enabled
        updateAccessStatus()
    }

    private func renderStatus(_ text: String) {
        status.stringValue = text
        status.textColor = .secondaryLabelColor
        statusRow.isHidden = text.isEmpty && !busy
        if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }

    private func showError(_ text: String) {
        status.stringValue = text
        status.textColor = .systemRed
        statusRow.isHidden = false
        progress.stopAnimation(nil)
    }

    private func describe(_ error: Error) -> String {
        (error as? DictationSettings.Invalid)?.description ?? error.localizedDescription
    }

    private func add(_ child: NSView) {
        form.addArrangedSubview(child)
        child.translatesAutoresizingMaskIntoConstraints = false
        child.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -40).isActive = true
        child.setContentHuggingPriority(.required, for: .vertical)
    }

    private func section(_ title: String, _ rows: [NSView]) -> NSView {
        SetupLayout.section(title, content: SetupLayout.group(rows, spacing: 10))
    }

    private func row(_ title: String, control: NSControl) -> NSView {
        let label = NSTextField(wrappingLabelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.maximumNumberOfLines = 2
        label.setContentHuggingPriority(.required, for: .vertical)
        control.setAccessibilityLabel(title)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            label.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.42),
            control.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.58, constant: -12),
        ])
        return row
    }

    private func toggle(_ title: String, id: String, key: WritableKeyPath<DictationSettings, Bool>) -> NSView {
        let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(changed(_:)))
        button.identifier = .init(id)
        switches.append((button, key))
        controls.append(button)
        return row(title, control: button)
    }

    private func number(_ title: String, id: String, key: WritableKeyPath<DictationSettings, Double>, hint: String) -> NSView {
        let field = NSTextField()
        configure(field, id: id)
        field.placeholderString = hint
        field.toolTip = hint
        numbers.append((field, key))
        return row(title, control: field)
    }

    private func configure(_ field: NSTextField, id: String) {
        field.identifier = .init(id)
        field.delegate = self
        field.target = self
        field.action = #selector(changed(_:))
        field.font = .systemFont(ofSize: 13)
        controls.append(field)
    }

    private func note(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.maximumNumberOfLines = 0
        return label
    }

    private func actionRow(_ views: [NSView]) -> NSView {
        let row = NSStackView(views: views + [SetupLayout.spacer()])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        for view in views { view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        row.setContentHuggingPriority(.required, for: .vertical)
        return row
    }

    private func button(_ button: NSButton, _ title: String, _ action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
        button.setAccessibilityLabel(title)
    }

    private func setItems(_ popup: NSPopUpButton, _ items: [(String, String, Bool)]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, value, enabled) in items {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = value
            item.isEnabled = enabled
            menu.addItem(item)
        }
        popup.menu = menu
    }

    private func choose(_ popup: NSPopUpButton, _ value: String) {
        if let index = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == value }) {
            popup.selectItem(at: index)
        }
    }

    private func value(_ popup: NSPopUpButton) -> String { popup.selectedItem?.representedObject as? String ?? "" }
}
