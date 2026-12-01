import AppKit
import CoreAudio

/// Hardware inventory and audio preview for MyWio. Preferences persist by
/// Core Audio UID, not by transient object ID or the displayed device name.
/// The meters and listening graph are opt-in and entirely separate from
/// meeting recording, so dismissing this window cannot stop a meeting.
@MainActor
final class AudioDevicesPane: NSObject {
    let view: NSView
    private let form = NSStackView()
    private let toggleMetersButton = NSButton()
    private var inputs: [AudioDevices.Descriptor] = []
    private var outputs: [AudioDevices.Descriptor] = []
    private var previews: [String: InputDevicePreview] = [:]
    private var meters: [String: NSLevelIndicator] = [:]
    private var listenButtons: [String: NSButton] = [:]
    private var errors: [String: NSTextField] = [:]
    private var listening: Set<String> = []
    private var timer: Timer?
    private var warnedAboutFeedback = false
    var isPreviewSuspended: Bool { suspendedForRecording }

    /// Recording owns the audio hardware. Monitoring must never compete
    /// with the capture engine while a session is starting or running.
    var isRecording: (() -> Bool)?
    private var suspendedForRecording = false

    override init() {
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 15
        view = SetupLayout.scroller(around: form)
        super.init()
        toggleMetersButton.title = "Start live meters"
        toggleMetersButton.target = self
        toggleMetersButton.action = #selector(toggleMeters(_:))
        reload()
    }

    func reload() {
        let wasRunning = timer != nil
        stopMeters(clearListening: false)
        inputs = AudioDevices.all().filter(\.isInput)
        outputs = AudioDevices.all().filter(\.isOutput)
        listening = listening.filter { uid in
            inputs.contains { $0.uid == uid && !AudioDevicePreferences.excludesInput(uid) }
        }
        meters.removeAll()
        listenButtons.removeAll()
        errors.removeAll()
        for subview in form.arrangedSubviews {
            form.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        form.addArrangedSubview(header())
        form.addArrangedSubview(heading("Microphones"))
        if inputs.isEmpty { form.addArrangedSubview(SetupLayout.detail("No input devices detected.")) }
        for (index, device) in inputs.enumerated() {
            form.addArrangedSubview(inputRow(device, index: index))
        }
        form.addArrangedSubview(heading("Speakers and headphones"))
        form.addArrangedSubview(SetupLayout.detail(
            "Outputs are listening destinations. macOS does not expose a separate live signal meter for every speaker; meeting playback is recorded from the calling application instead.",
            lines: 3))
        if outputs.isEmpty { form.addArrangedSubview(SetupLayout.detail("No output devices detected.")) }
        for (index, device) in outputs.enumerated() {
            form.addArrangedSubview(outputRow(device, index: index))
        }
        form.addArrangedSubview(SetupLayout.detail(
            "Exclude blocks a device in MyWio across restarts, not system-wide. Preview audio is never recorded. Listening is off until you explicitly enable it; use headphones to prevent feedback.",
            lines: 4))
        if wasRunning { startMeters() }
    }

    private func header() -> NSView {
        let title = SetupLayout.title("MyWio audio routing")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        let refresh = NSButton(
            title: "Refresh devices", target: self, action: #selector(refreshClicked(_:)))
        refresh.bezelStyle = .rounded
        let mix = NSButton(
            title: "Listen to all inputs", target: self, action: #selector(listenAllClicked(_:)))
        mix.bezelStyle = .rounded
        let stack = NSStackView(views: [title, SetupLayout.spacer(), toggleMetersButton, refresh, mix])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        return stack
    }

    private func heading(_ text: String) -> NSView {
        let label = SetupLayout.title(text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    private func inputRow(_ device: AudioDevices.Descriptor, index: Int) -> NSView {
        let excluded = AudioDevicePreferences.excludesInput(device.uid)
        let preferred = AudioDevicePreferences.preferredInputUID() == device.uid
        let name = SetupLayout.title(device.name)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = device.uid
        name.widthAnchor.constraint(equalToConstant: 145).isActive = true

        let meter = NSLevelIndicator()
        meter.levelIndicatorStyle = .continuousCapacity
        meter.minValue = 0
        meter.maxValue = 1
        meter.warningValue = 0.65
        meter.criticalValue = 0.9
        meter.doubleValue = 0
        meter.widthAnchor.constraint(equalToConstant: 90).isActive = true
        meters[device.uid] = meter

        let choose = NSButton(title: preferred ? "Preferred" : "Prefer", target: self,
                              action: #selector(preferInput(_:)))
        choose.tag = index
        choose.isEnabled = !excluded

        let hear = NSButton(checkboxWithTitle: "Listen", target: self,
                            action: #selector(listenInput(_:)))
        hear.tag = index
        hear.state = listening.contains(device.uid) ? .on : .off
        hear.isEnabled = !excluded && !suspendedForRecording
        listenButtons[device.uid] = hear

        let exclude = NSButton(checkboxWithTitle: "Exclude", target: self,
                               action: #selector(excludeInput(_:)))
        exclude.tag = index
        exclude.state = excluded ? .on : .off

        let line = NSStackView(views: [name, meter, choose, hear, exclude])
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 8
        let error = SetupLayout.status("")
        errors[device.uid] = error
        let row = NSStackView(views: [line, error])
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 2
        return row
    }

    private func outputRow(_ device: AudioDevices.Descriptor, index: Int) -> NSView {
        let excluded = AudioDevicePreferences.excludesOutput(device.uid)
        let active = AudioDevicePreferences.monitorOutputUID() == device.uid
        let name = SetupLayout.title(device.name)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = device.uid
        name.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let select = NSButton(
            title: active ? "Monitoring here" : "Monitor here", target: self,
            action: #selector(selectOutput(_:)))
        select.tag = index
        select.isEnabled = !excluded
        let exclude = NSButton(checkboxWithTitle: "Exclude", target: self,
                               action: #selector(excludeOutput(_:)))
        exclude.tag = index
        exclude.state = excluded ? .on : .off
        let row = NSStackView(views: [name, SetupLayout.spacer(), select, exclude])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func monitorOutputID() -> AudioObjectID? {
        guard let uid = AudioDevicePreferences.monitorOutputUID(),
              !AudioDevicePreferences.excludesOutput(uid)
        else { return nil }
        return outputs.first { $0.uid == uid }?.id
    }

    private func startMeters() {
        guard !suspendedForRecording, isRecording?() != true else { return }
        stopMeters(clearListening: false)
        let outputID = monitorOutputID()
        for input in inputs where !AudioDevicePreferences.excludesInput(input.uid) {
            let probe = InputDevicePreview()
            do {
                try probe.start(inputID: input.id, outputID: outputID)
                previews[input.uid] = probe
                errors[input.uid]?.stringValue = ""
                // Listening is separate from the meter. If routing audio
                // to the selected speakers fails, keep the device's HAL
                // meter alive rather than treating its microphone as broken.
                if listening.contains(input.uid), outputID != nil {
                    do {
                        try probe.setListening(true)
                    } catch {
                        listening.remove(input.uid)
                        listenButtons[input.uid]?.state = .off
                        let detail = error.localizedDescription
                        errors[input.uid]?.stringValue = probe.isMetering
                            ? "Listening unavailable (meter still active): \(detail)"
                            : "Listening and metering unavailable: \(detail)"
                    }
                }
            } catch {
                errors[input.uid]?.stringValue =
                    "Meter unavailable: \(error.localizedDescription)"
            }
        }
        toggleMetersButton.title = "Stop live meters"
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard let window = view.window, window.isVisible else {
            stopMeters(clearListening: true)
            return
        }
        for (uid, meter) in meters {
            meter.doubleValue = Double(previews[uid]?.peak ?? 0)
        }
    }

    /// Stop and release every preview before the authoritative recording
    /// opens its Core Audio devices, including while Settings stays visible.
    func suspendForRecording() {
        stopMeters()
        suspendedForRecording = true
        toggleMetersButton.isEnabled = false
        toggleMetersButton.title = "Meters paused for recording"
        for button in listenButtons.values { button.isEnabled = false }
    }

    /// An unsuccessful attempt also needs to re-enable preview controls.
    func recordingDidFinish() {
        suspendedForRecording = false
        toggleMetersButton.isEnabled = true
        toggleMetersButton.title = "Start live meters"
        for input in inputs {
            listenButtons[input.uid]?.isEnabled =
                !AudioDevicePreferences.excludesInput(input.uid)
        }
    }

    func stopMeters(clearListening: Bool = true) {
        timer?.invalidate()
        timer = nil
        for probe in previews.values { probe.stop() }
        previews.removeAll()
        if clearListening {
            listening.removeAll()
            for button in listenButtons.values { button.state = .off }
        }
        toggleMetersButton.title = suspendedForRecording
            ? "Meters paused for recording" : "Start live meters"
        for meter in meters.values { meter.doubleValue = 0 }
    }

    @objc private func refreshClicked(_ sender: NSButton) { reload() }

    @objc private func toggleMeters(_ sender: NSButton) {
        guard !suspendedForRecording, isRecording?() != true else { return }
        if timer != nil { stopMeters() ; reload() }
        else { startMeters() }
    }

    @objc private func preferInput(_ sender: NSButton) {
        guard inputs.indices.contains(sender.tag) else { return }
        let uid = inputs[sender.tag].uid
        AudioDevicePreferences.setPreferredInput(uid)
        reload()
    }

    @objc private func excludeInput(_ sender: NSButton) {
        guard inputs.indices.contains(sender.tag) else { return }
        let uid = inputs[sender.tag].uid
        let excluded = sender.state == .on
        if excluded && inputs.filter({ !AudioDevicePreferences.excludesInput($0.uid) }).count <= 1 {
            sender.state = .off
            let alert = NSAlert()
            alert.messageText = "Keep at least one usable microphone"
            alert.informativeText = "MyWio will not silently record an excluded input. Connect another microphone before excluding the last one."
            alert.runModal()
            return
        }
        AudioDevicePreferences.setInputExcluded(uid, excluded)
        listening.remove(uid)
        reload()
    }

    @objc private func selectOutput(_ sender: NSButton) {
        guard outputs.indices.contains(sender.tag) else { return }
        AudioDevicePreferences.setMonitorOutput(outputs[sender.tag].uid)
        reload()
    }

    @objc private func excludeOutput(_ sender: NSButton) {
        guard outputs.indices.contains(sender.tag) else { return }
        AudioDevicePreferences.setOutputExcluded(
            outputs[sender.tag].uid, sender.state == .on)
        reload()
    }

    private func hasMonitoringOutput() -> Bool {
        guard monitorOutputID() != nil else {
            let alert = NSAlert()
            alert.messageText = "Select an output for monitoring"
            alert.informativeText = "Choose Monitor here beside headphones or another output device before listening to microphones."
            alert.runModal()
            return false
        }
        return true
    }

    private func confirmListening() -> Bool {
        guard !warnedAboutFeedback else { return true }
        let alert = NSAlert()
        alert.messageText = "Use headphones for microphone monitoring"
        alert.informativeText = "Playing a live microphone through speakers can produce very loud feedback. Listening starts at low volume and is not part of the meeting recording."
        alert.addButton(withTitle: "Enable listening")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        warnedAboutFeedback = true
        return true
    }

    @objc private func listenInput(_ sender: NSButton) {
        guard !suspendedForRecording, isRecording?() != true else {
            sender.state = .off
            return
        }
        guard inputs.indices.contains(sender.tag) else { return }
        let uid = inputs[sender.tag].uid
        guard sender.state == .off || (hasMonitoringOutput() && confirmListening()) else {
            sender.state = .off
            return
        }
        if sender.state == .on { listening.insert(uid) } else { listening.remove(uid) }
        if timer == nil {
            if sender.state == .on { startMeters() }
            return
        }
        guard let preview = previews[uid] else {
            listening.remove(uid)
            sender.state = .off
            return
        }
        do {
            try preview.setListening(sender.state == .on)
            errors[uid]?.stringValue = ""
        } catch {
            listening.remove(uid)
            sender.state = .off
            let detail = error.localizedDescription
            errors[uid]?.stringValue = preview.isMetering
                ? "Listening unavailable (meter still active): \(detail)"
                : "Listening and metering unavailable: \(detail)"
        }
    }

    @objc private func listenAllClicked(_ sender: NSButton) {
        guard !suspendedForRecording, isRecording?() != true else { return }
        guard hasMonitoringOutput() && confirmListening() else { return }
        for input in inputs where !AudioDevicePreferences.excludesInput(input.uid) {
            listening.insert(input.uid)
        }
        reload()
        if timer == nil { startMeters() }
    }
}
