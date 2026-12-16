import AppKit

enum DictationPhase: Equatable, Sendable {
    case idle, preparing, listening, processing, completed, failed

    var isBusy: Bool { self == .preparing || self == .listening || self == .processing }
}

/// Positioning is independent of a real screen so monitor removal, different
/// origins and changes of scale can be checked without moving a user's windows.
enum DictationIndicatorGeometry {
    static func frame(size: CGSize, visibleFrame: CGRect, placement: DictationIndicatorPlacement,
                      position: DictationIndicatorPosition, margin: Double) -> CGRect {
        let inset = min(max(0, margin), Double(min(visibleFrame.width, visibleFrame.height)) / 4)
        let area = visibleFrame.insetBy(dx: inset, dy: inset)
        let width = min(size.width, area.width)
        let height = min(size.height, area.height)
        let fractions: (Double, Double)
        switch placement {
        case .topLeft: fractions = (0, 1)
        case .topCenter: fractions = (0.5, 1)
        case .topRight: fractions = (1, 1)
        case .middleLeft: fractions = (0, 0.5)
        case .center: fractions = (0.5, 0.5)
        case .middleRight: fractions = (1, 0.5)
        case .bottomLeft: fractions = (0, 0)
        case .bottomCenter: fractions = (0.5, 0)
        case .bottomRight: fractions = (1, 0)
        case .custom: fractions = (min(1, max(0, position.x)), min(1, max(0, position.y)))
        }
        return CGRect(x: area.minX + (area.width - width) * fractions.0,
                      y: area.minY + (area.height - height) * fractions.1,
                      width: width, height: height)
    }

    static func position(frame: CGRect, visibleFrame: CGRect, displayID: UInt32?,
                         margin: Double) -> DictationIndicatorPosition {
        let inset = min(max(0, margin), Double(min(visibleFrame.width, visibleFrame.height)) / 4)
        let area = visibleFrame.insetBy(dx: inset, dy: inset)
        return .init(displayID: displayID,
                     x: min(1, max(0, (frame.minX - area.minX) / max(1, area.width - frame.width))),
                     y: min(1, max(0, (frame.minY - area.minY) / max(1, area.height - frame.height))))
    }
}

@MainActor
final class DictationIndicator: NSObject {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class Backdrop: NSVisualEffectView {
        var moved: (() -> Void)?
        private var dragOrigin: CGPoint?
        private var pointerOrigin: CGPoint?

        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            var current = hit
            while let view = current, view !== self {
                if view is NSButton { return hit }
                current = view.superview
            }
            return hit == nil ? nil : self
        }

        override func mouseDown(with event: NSEvent) {
            dragOrigin = window?.frame.origin
            pointerOrigin = NSEvent.mouseLocation
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragOrigin, let pointerOrigin else { return }
            let pointer = NSEvent.mouseLocation
            window?.setFrameOrigin(CGPoint(x: dragOrigin.x + pointer.x - pointerOrigin.x,
                                           y: dragOrigin.y + pointer.y - pointerOrigin.y))
        }

        override func mouseUp(with event: NSEvent) {
            defer { dragOrigin = nil; pointerOrigin = nil }
            if let dragOrigin, window?.frame.origin != dragOrigin { moved?() }
        }
    }

    private let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let clock = NSTextField(labelWithString: "")
    private let meter = NSLevelIndicator()
    private let spinner = NSProgressIndicator()
    private let stopButton = NSButton()
    private let cancelButton = NSButton()
    private let row = NSStackView()
    private var scaledConstraints: [(NSLayoutConstraint, CGFloat)] = []
    private var buttonSizeConstraints: [NSLayoutConstraint] = []
    private var settings = DictationSettings.defaults
    private var selectedDisplay: UInt32?
    private var screenObserver: DictationObservation?

    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onMove: ((DictationIndicatorPosition) -> Void)?

    override init() {
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityLabel(localised("Dictation status", "Состояние диктовки"))

        let background = Backdrop()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 18
        background.layer?.masksToBounds = true
        background.moved = { [weak self] in self?.rememberPosition() }
        panel.contentView = background

        icon.imageScaling = .scaleProportionallyDown
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clock.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        clock.textColor = .secondaryLabelColor
        meter.levelIndicatorStyle = .continuousCapacity
        meter.minValue = 0
        meter.maxValue = 1
        meter.warningValue = 0.7
        meter.criticalValue = 0.95
        meter.setAccessibilityLabel(localised("Microphone level", "Уровень микрофона"))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop dictation")
        stopButton.toolTip = localised("Stop and transcribe", "Завершить и расшифровать")
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        cancelButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Cancel dictation")
        cancelButton.toolTip = localised("Cancel", "Отмена")
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        for button in [stopButton, cancelButton] {
            button.bezelStyle = .circular
            button.isBordered = false
            button.imagePosition = .imageOnly
        }

        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.detachesHiddenViews = true
        row.spacing = 10
        let items: [NSView] = [icon, title, clock, meter, spinner, stopButton, cancelButton]
        for view in items { row.addArrangedSubview(view) }
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        let proportional = [
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 26),
            meter.widthAnchor.constraint(equalToConstant: 55),
            meter.heightAnchor.constraint(equalToConstant: 10),
        ]
        scaledConstraints = proportional.map { ($0, $0.constant) }
        buttonSizeConstraints = [
            stopButton.widthAnchor.constraint(equalToConstant: 24),
            stopButton.heightAnchor.constraint(equalToConstant: 24),
            cancelButton.widthAnchor.constraint(equalToConstant: 24),
            cancelButton.heightAnchor.constraint(equalToConstant: 24),
        ]
        NSLayoutConstraint.activate(proportional + buttonSizeConstraints + [
            row.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        screenObserver = DictationObservation(name: NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
    }

    func show(phase: DictationPhase, message: String, elapsed: Double = 0, level: Double = 0,
              settings: DictationSettings) {
        let shouldPosition = !panel.isVisible || self.settings.indicatorPlacement != settings.indicatorPlacement
            || self.settings.indicatorDisplayID != settings.indicatorDisplayID
            || self.settings.indicatorPosition != settings.indicatorPosition
            || self.settings.indicatorScale != settings.indicatorScale
            || self.settings.indicatorMargin != settings.indicatorMargin
        let updateClockOnly = panel.isVisible && phase == .listening && !stopButton.isHidden
            && self.settings == settings && title.stringValue == message
        if !panel.isVisible { selectedDisplay = nil }
        self.settings = settings
        title.stringValue = message
        title.toolTip = message
        title.setAccessibilityLabel(message)
        clock.stringValue = String(format: "%d:%02d", Int(max(0, elapsed)) / 60, Int(max(0, elapsed)) % 60)
        clock.isHidden = !settings.showTimer || phase != .listening
        meter.isHidden = !settings.showLevelMeter || phase != .listening
        meter.doubleValue = min(1, max(0, level))
        if updateClockOnly { return }
        stopButton.isHidden = phase != .listening
        let showsProgress = phase == .preparing || phase == .processing
        spinner.isHidden = !showsProgress
        if showsProgress { spinner.startAnimation(nil) }
        else { spinner.stopAnimation(nil) }
        let symbol: String
        switch phase {
        case .listening: symbol = "mic.fill"
        case .preparing: symbol = "arrow.down.circle"
        case .processing: symbol = "waveform"
        case .completed: symbol = "checkmark.circle.fill"
        case .failed: symbol = "exclamationmark.circle.fill"
        case .idle: symbol = "mic"
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: message)
        icon.contentTintColor = phase == .listening ? .systemRed : phase == .failed ? .systemOrange : .controlAccentColor
        panel.alphaValue = settings.indicatorOpacity
        let scale = CGFloat(settings.indicatorScale)
        row.spacing = 10 * scale
        for (constraint, base) in scaledConstraints { constraint.constant = base * scale }
        // Small indicators keep usable stop/cancel hit targets while the other
        // dimensions shrink together with the text and window.
        for constraint in buttonSizeConstraints { constraint.constant = max(24, 24 * scale) }
        title.font = .systemFont(ofSize: 13 * scale, weight: .semibold)
        clock.font = .monospacedDigitSystemFont(ofSize: 11 * scale, weight: .medium)
        icon.symbolConfiguration = .init(pointSize: 18 * scale, weight: .regular)
        let buttonSymbols = NSImage.SymbolConfiguration(pointSize: max(11, 13 * scale), weight: .regular)
        for button in [stopButton, cancelButton] {
            button.image = button.image?.withSymbolConfiguration(buttonSymbols)
        }
        spinner.controlSize = scale >= 1.5 ? .regular : .small
        panel.contentView?.layer?.cornerRadius = 18 * scale
        if shouldPosition { reposition() }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        spinner.stopAnimation(nil)
        panel.orderOut(nil)
    }
    var isVisible: Bool { panel.isVisible }

    private func reposition() {
        guard let screen = screen() else { return }
        selectedDisplay = Self.displayID(screen)
        let frame = DictationIndicatorGeometry.frame(
            size: CGSize(width: 370 * settings.indicatorScale, height: 62 * settings.indicatorScale),
            visibleFrame: screen.visibleFrame, placement: settings.indicatorPlacement,
            position: settings.indicatorPosition, margin: settings.indicatorMargin)
        panel.setFrame(frame, display: true)
    }

    private func screen() -> NSScreen? {
        let wanted = settings.indicatorDisplayID
            ?? (settings.indicatorPlacement == .custom ? settings.indicatorPosition.displayID : selectedDisplay)
        if let wanted, let screen = NSScreen.screens.first(where: { Self.displayID($0) == wanted }) { return screen }
        return NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func rememberPosition() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? panel.screen ?? NSScreen.main
        guard let screen else { return }
        let position = DictationIndicatorGeometry.position(
            frame: panel.frame, visibleFrame: screen.visibleFrame,
            displayID: Self.displayID(screen), margin: settings.indicatorMargin)
        settings.indicatorPlacement = .custom
        settings.indicatorDisplayID = position.displayID
        settings.indicatorPosition = position
        reposition()
        onMove?(position)
    }

    static func displayID(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    @objc private func stopClicked() { onStop?() }
    @objc private func cancelClicked() { onCancel?() }

}
