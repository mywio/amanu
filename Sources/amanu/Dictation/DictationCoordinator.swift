import AppKit
@preconcurrency import AVFoundation

/// A dictation owns its settings and destination from start to finish. A new
/// request invalidates every asynchronous result from the previous one.
@MainActor
final class DictationCoordinator {
    /// Capture, recognition and delivery already expose their own test seams.
    /// Omitting these peripheral controls lets the same coordinator run without
    /// registering global keys or presenting windows.
    @MainActor
    struct Controls {
        var shortcut: DictationShortcut? = nil
        var cancelShortcut: DictationShortcut? = nil
        var indicator: DictationIndicator? = nil
        var preview: DictationIndicator? = nil

        static var live: Controls {
            Controls(shortcut: .init(), cancelShortcut: .init(), indicator: .init(), preview: .init())
        }
    }

    private let capture: DictationAudioCapture
    private let transcriber: DictationTranscriber
    private let delivery: DictationTextDelivery
    private let shortcut: DictationShortcut?
    private let cancelShortcut: DictationShortcut?
    private let indicator: DictationIndicator?
    private let preview: DictationIndicator?
    private let requestMicrophoneAccess: @MainActor () async -> Bool
    private let cuePlayer: (@MainActor (String, DictationSettings) -> Double)?
    private let preferencesURL: URL
    private var preferences = DictationSettings.defaults
    private var sessionSettings = DictationSettings.defaults
    private var target: DictationTextDelivery.Target?
    private var task: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var warmupTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var ticker: Timer?
    private var settingsObserver: DictationObservation?
    private var epoch: UInt64 = 0
    private var running = false
    private var recordingShortcut = false
    private var shortcutHeld = false
    private var startedFromHoldShortcut = false
    private var interruptedByMeeting = false
    private var handingOffToMeeting = false
    private var cue: NSSound?
    private var activity: NSObjectProtocol?
    private(set) var phase: DictationPhase = .idle
    private(set) var message = ""
    private(set) var lastText: String?

    var isMeetingRecording: (() -> Bool)?
    var onCaptureChange: ((Bool) -> Void)?
    var onStateChange: ((DictationPhase, String) -> Void)?
    var onOpenSettings: (() -> Void)?
    var isCapturing: Bool { phase == .listening }
    var isBusy: Bool { phase.isBusy }

    init(capture: DictationAudioCapture = .init(), transcriber: DictationTranscriber = .init(),
         delivery: DictationTextDelivery = .init(), controls: Controls = .live,
         microphoneAccess: (@MainActor () async -> Bool)? = nil,
         cuePlayer: (@MainActor (String, DictationSettings) -> Double)? = nil) {
        self.capture = capture
        self.transcriber = transcriber
        self.delivery = delivery
        shortcut = controls.shortcut
        cancelShortcut = controls.cancelShortcut
        indicator = controls.indicator
        preview = controls.preview
        requestMicrophoneAccess = microphoneAccess ?? Self.microphoneAccess
        self.cuePlayer = cuePlayer
        // NotificationCenter callbacks do not inherit the initiating task's
        // Home, so keep the coordinator attached to its original preferences.
        preferencesURL = DictationSettingsStore.path
        shortcut?.onPress = { [weak self] in self?.shortcutPressed() }
        shortcut?.onRelease = { [weak self] in self?.shortcutReleased() }
        cancelShortcut?.onPress = { [weak self] in self?.cancel() }
        indicator?.onStop = { [weak self] in self?.stop() }
        indicator?.onCancel = { [weak self] in self?.cancel() }
        indicator?.onMove = { [weak self] position in self?.savePosition(position) }
        preview?.onMove = { [weak self] position in self?.savePosition(position) }
        preview?.onCancel = { [weak self] in self?.preview?.hide() }
        preview?.onStop = { [weak self] in self?.preview?.hide() }
    }

    func activate() {
        guard !running else { return }
        running = true
        settingsObserver = DictationObservation(name: .dictationSettingsChanged) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadSettings() }
        }
        reloadSettings()
    }

    func waitForShutdown() async {
        shutdown()
        await releaseTask?.value
    }

    func shutdown() {
        guard running else { return }
        if !phase.isBusy { unloadModel() }
        dismissTask?.cancel()
        indicator?.hide()
        running = false
        warmupTask?.cancel()
        warmupTask = nil
        cancel(showMessage: false)
        shortcut?.unregister()
        cancelShortcut?.unregister()
        preview?.hide()
        settingsObserver = nil
    }

    func reloadSettings() {
        do {
            let next = try DictationSettingsStore.read(from: preferencesURL)
            let changedShortcut = next.shortcut != preferences.shortcut
                || next.cancelShortcut != preferences.cancelShortcut
                || next.shortcutMode != preferences.shortcutMode
            let changedModel = next.model != preferences.model
            let startedPrewarming = next.prepareModelInBackground && !preferences.prepareModelInBackground
            let enabledNow = next.enabled && !preferences.enabled
            let changedRecognition = changedModel || next.language != preferences.language
                || next.microphoneUID != preferences.microphoneUID
            preferences = next
            if phase.isBusy && (!next.enabled || changedShortcut || changedRecognition) {
                cancel(showMessage: false)
            }
            if (changedModel || !next.enabled) && !phase.isBusy { unloadModel() }
            if !next.enabled || !next.prepareModelInBackground {
                warmupTask?.cancel()
                warmupTask = nil
            } else if running && !phase.isBusy && (changedModel || startedPrewarming || enabledNow) {
                prewarmModel()
            }
            if !phase.isBusy || changedShortcut { registerShortcuts() }
            if indicator?.isVisible == true { present() }
            if preview?.isVisible == true { showPreview() }
            if !phase.isBusy { onStateChange?(phase, message) }
        } catch {
            cancel(showMessage: false)
            preferences.enabled = false
            shortcut?.unregister()
            cancelShortcut?.unregister()
            setStatus(.failed, localised("Cannot read dictation settings: ", "Не удалось прочитать настройки диктовки: ")
                + String(describing: error), showIndicator: false)
        }
    }

    func suspendShortcuts(_ suspended: Bool) {
        recordingShortcut = suspended
        if suspended {
            cancel(showMessage: false)
            shortcut?.unregister()
            cancelShortcut?.unregister()
        } else { registerShortcuts() }
    }

    func toggle() {
        switch phase {
        case .listening: stop()
        case .preparing, .processing: cancel()
        default: start()
        }
    }

    func start(fromShortcut: Bool = false) {
        guard running, !phase.isBusy else { return }
        guard preferences.enabled else {
            setStatus(.failed, localised("Enable Dictation in Settings first.", "Сначала включите диктовку в настройках."))
            dismissAfterResult()
            onOpenSettings?()
            return
        }
        guard isMeetingRecording?() != true else {
            setStatus(.failed, localised("Finish the meeting recording before dictating.",
                                        "Завершите запись встречи перед диктовкой."))
            dismissAfterResult()
            return
        }
        preview?.hide()
        dismissTask?.cancel()
        idleTask?.cancel()
        // Keep the previous completed text recoverable until recognition
        // produces its replacement, including if preparation is interrupted.
        sessionSettings = preferences
        interruptedByMeeting = false
        startedFromHoldShortcut = fromShortcut && preferences.shortcutMode == .hold
        target = delivery.captureTarget()
        epoch &+= 1
        let request = epoch
        let settings = sessionSettings
        // Permission and the optional cue are the only prerequisites for
        // listening. The model may warm independently during capture and
        // will finish loading when the user stops, if still needed.
        setStatus(.preparing, localised("Starting microphone…", "Запуск микрофона…"))
        guard epoch == request, phase == .preparing else { return }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try check(request)
                try DictationTranscriber.validate(language: DictationTranscriber.normalizedLanguage(settings.language),
                                                 for: settings.model)
                guard await requestMicrophoneAccess() else {
                    throw DictationSettings.Invalid(description: localised(
                        "Allow Amanu in System Settings → Privacy & Security → Microphone.",
                        "Разрешите микрофон для Amanu в настройках конфиденциальности macOS."))
                }
                try check(request)
                if startedFromHoldShortcut && !shortcutHeld {
                    throw CancellationError()
                }
                // The start cue finishes before microphone capture begins, so
                // it cannot become the first sound handed to recognition.
                let cueDuration = playCue(settings.startSound, settings: settings)
                if cueDuration > 0 { try await Task.sleep(for: .seconds(cueDuration)) }
                try check(request)
                guard isMeetingRecording?() != true else { throw CancellationError() }
                onCaptureChange?(true)
                // Suspending other audio controls can synchronously start a
                // meeting. Its handoff must win before this opens the mic.
                try check(request)
                guard isMeetingRecording?() != true else { throw CancellationError() }
                try capture.start(settings: settings)
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Amanu is listening for dictation")
                setStatus(.listening, localised("Listening", "Слушаю"))
                if epoch == request && phase == .listening { startTimer() }
            } catch is CancellationError {
                if epoch == request { cancel(showMessage: false) }
            } catch {
                if epoch == request { fail(error) }
            }
        }
    }

    func stop() {
        guard phase == .listening else { return }
        // Leave listening before draining or notifying observers. A duplicate
        // or reentrant meeting callback must not stop/decode this utterance twice.
        phase = .processing
        let request = epoch
        ticker?.invalidate()
        ticker = nil
        let samples = capture.stop()
        finishCapture()
        guard epoch == request else { return }
        if let error = capture.failure { fail(error); return }
        let settings = sessionSettings
        if !interruptedByMeeting { _ = playCue(settings.stopSound, settings: settings) }
        let destination = target
        setStatus(.processing, localised("Transcribing locally…", "Локальная расшифровка…"))
        guard epoch == request, phase == .processing else { return }
        let previousRelease = releaseTask
        let warmup = warmupTask
        task = Task { [weak self] in
            guard let self else { return }
            do {
                await previousRelease?.value
                await warmup?.value
                try check(request)
                let text = try await transcriber.transcribe(
                    samples: samples, model: settings.model, language: settings.language)
                try check(request)
                if text.isEmpty {
                    setStatus(.completed, localised("No speech detected", "Речь не обнаружена"))
                } else if let destination {
                    // A meeting can arrive after stop(), while recognition is
                    // already running. Read the handoff flag only at delivery.
                    let mode: DictationOutputMode = interruptedByMeeting ? .clipboard : settings.outputMode
                    let result = delivery.deliver(text, mode: mode, target: destination)
                    lastText = text
                    setStatus(result.copied ? .completed : .failed, result.message)
                }
                target = nil
                task = nil
                scheduleIdleRelease()
                dismissAfterResult()
            } catch is CancellationError {
                if epoch == request { cancel(showMessage: false) }
            } catch {
                if epoch == request { fail(error) }
            }
        }
    }

    func cancel(showMessage: Bool = true) {
        guard phase.isBusy else { return }
        cancelShortcut?.unregister()
        epoch &+= 1
        task?.cancel()
        task = nil
        dismissTask?.cancel()
        ticker?.invalidate()
        ticker = nil
        cue?.stop()
        cue = nil
        capture.cancel()
        finishCapture()
        target = nil
        shortcutHeld = false
        startedFromHoldShortcut = false
        interruptedByMeeting = false
        unloadModel()
        phase = .idle
        message = showMessage ? localised("Dictation cancelled", "Диктовка отменена") : ""
        indicator?.hide()
        onStateChange?(phase, message)
    }

    /// Release the microphone before the meeting opens it, but finish any
    /// captured speech. The call may move focus, so its result is clipboard-only.
    func meetingWillStart() {
        guard !handingOffToMeeting else { return }
        handingOffToMeeting = true
        defer { handingOffToMeeting = false }
        preview?.hide()
        switch phase {
        case .preparing:
            // There are no samples yet, and the pending start must not open
            // the microphone after model preparation or permission completes.
            cancel(showMessage: false)
        case .listening:
            interruptedByMeeting = true
            cue?.stop()
            cue = nil
            stop()
        case .processing:
            interruptedByMeeting = true
            cue?.stop()
            cue = nil
        default:
            break
        }
    }

    func prepareModel() {
        guard running, !phase.isBusy else { return }
        startedFromHoldShortcut = false
        idleTask?.cancel()
        dismissTask?.cancel()
        epoch &+= 1
        let request = epoch
        let model = preferences.model
        let previousRelease = releaseTask
        setStatus(.preparing, localised("Preparing local model…", "Подготовка локальной модели…"))
        guard epoch == request, phase == .preparing else { return }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                if let previousRelease { await previousRelease.value }
                try check(request)
                await warmupTask?.value
                try check(request)
                try await transcriber.prepare(model: model)
                try check(request)
                setStatus(.completed, localised("Local model ready", "Локальная модель готова"))
                task = nil
                if preferences.modelIdleSeconds > 0 { scheduleIdleRelease() }
                dismissAfterResult()
            } catch is CancellationError {
                if epoch == request { cancel(showMessage: false) }
            } catch {
                if epoch == request { fail(error) }
            }
        }
    }

    func copyLastText() {
        guard !phase.isBusy, let lastText else { return }
        if delivery.copy(lastText) {
            setStatus(.completed, localised("Copied", "Скопировано"))
        } else {
            setStatus(.failed, localised("Could not copy the text. Try Copy again.",
                                         "Не удалось скопировать текст. Попробуйте ещё раз."))
        }
        dismissAfterResult()
    }

    func showPreview() {
        guard !phase.isBusy else { present(); return }
        preview?.show(phase: .listening, message: localised("Drag to position", "Перетащите индикатор"),
                     elapsed: 12, level: 0.55, settings: preferences)
        // Preview stays until dismissed so positioning does not race a timer.
    }

    func hidePreview() { preview?.hide() }

    private func registerShortcuts() {
        guard running, !recordingShortcut, preferences.enabled else {
            shortcut?.unregister()
            cancelShortcut?.unregister()
            return
        }
        do {
            try shortcut?.register(preferences.shortcut)
            if phase.isBusy { try cancelShortcut?.register(preferences.cancelShortcut) }
        } catch {
            shortcut?.unregister()
            cancelShortcut?.unregister()
            setStatus(.failed, (error as? LocalizedError)?.errorDescription ?? String(describing: error),
                      showIndicator: false)
        }
    }

    private func shortcutPressed() {
        shortcutHeld = true
        if preferences.shortcutMode == .toggle { toggle() }
        else if !phase.isBusy { start(fromShortcut: true) }
    }

    private func shortcutReleased() {
        shortcutHeld = false
        guard startedFromHoldShortcut else { return }
        if phase == .listening { stop() }
        else if phase == .preparing { cancel() }
    }

    private func startTimer() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        guard phase == .listening else { return }
        if let error = capture.failure { fail(error) }
        else if capture.reachedLimit { stop() }
        else { present() }
    }

    private func fail(_ error: Error) {
        epoch &+= 1
        task?.cancel()
        task = nil
        cue?.stop()
        cue = nil
        startedFromHoldShortcut = false
        ticker?.invalidate()
        ticker = nil
        capture.cancel()
        finishCapture()
        target = nil
        setStatus(.failed, (error as? LocalizedError)?.errorDescription ?? String(describing: error))
        scheduleIdleRelease()
        dismissAfterResult()
    }

    private func finishCapture() {
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        onCaptureChange?(false)
    }

    private func setStatus(_ phase: DictationPhase, _ message: String, showIndicator: Bool = true) {
        if !phase.isBusy {
            cancelShortcut?.unregister()
        } else if !self.phase.isBusy && !recordingShortcut && preferences.enabled {
            do { try cancelShortcut?.register(preferences.cancelShortcut) }
            catch {
                setStatus(.failed, error.localizedDescription)
                dismissAfterResult()
                return
            }
        }
        self.phase = phase
        self.message = message
        if showIndicator { present() }
        onStateChange?(phase, message)
    }

    private func present() {
        indicator?.show(phase: phase, message: message, elapsed: capture.elapsedSeconds,
                       level: capture.level, settings: preferences)
    }

    private func check(_ request: UInt64) throws {
        try Task.checkCancellation()
        guard epoch == request, running else { throw CancellationError() }
    }

    private static func microphoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    @discardableResult
    private func playCue(_ name: String, settings: DictationSettings) -> Double {
        guard settings.audioCuesEnabled, settings.cueVolume > 0 else { return 0 }
        if let cuePlayer { return cuePlayer(name, settings) }
        guard let sound = NSSound(named: NSSound.Name(name)) else { return 0 }
        cue?.stop()
        sound.volume = Float(settings.cueVolume)
        cue = sound
        sound.play()
        return max(0, sound.duration)
    }

    private func savePosition(_ position: DictationIndicatorPosition) {
        do {
            var settings = try DictationSettingsStore.read(from: preferencesURL)
            settings.indicatorPlacement = .custom
            settings.indicatorPosition = position
            settings.indicatorDisplayID = position.displayID
            try DictationSettingsStore.save(settings, to: preferencesURL)
        } catch {
            // A failed preference write must not move a live capture out of
            // its listening state and leave it running without a stop path.
            onStateChange?(phase, localised("Could not save indicator position: ",
                                           "Не удалось сохранить позицию индикатора: ")
                + String(describing: error))
        }
    }

    /// Background model warm-up never opens the microphone and never sets
    /// the foreground dictation phase. If the first utterance begins before
    /// it completes, the capture still starts immediately.
    private func prewarmModel() {
        warmupTask?.cancel()
        guard running, preferences.enabled, preferences.prepareModelInBackground else {
            warmupTask = nil
            return
        }
        let selected = preferences.model
        let precedingRelease = releaseTask
        warmupTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            if let precedingRelease { await precedingRelease.value }
            do {
                try Task.checkCancellation()
                try await transcriber.prepare(model: selected)
                try Task.checkCancellation()
                if running, !phase.isBusy, preferences.enabled, preferences.model == selected, preferences.modelIdleSeconds > 0 {
                    scheduleIdleRelease()
                }
            } catch is CancellationError {
                // Disabled, model changed, or shutdown; no UI error.
            } catch {
                // A missing/corrupt model must not prevent microphone capture.
                // The foreground transcription will surface this error if
                // the user finishes an utterance with the same model.
                FileHandle.standardError.write(
                    Data("dictation prewarm: \(error)\n".utf8))
            }
        }
    }

    private func unloadModel() {
        warmupTask?.cancel()
        warmupTask = nil
        idleTask?.cancel()
        let previous = releaseTask
        releaseTask = Task { [transcriber] in
            if let previous { await previous.value }
            await transcriber.release()
        }
    }

    private func scheduleIdleRelease() {
        idleTask?.cancel()
        let interval = preferences.modelIdleSeconds
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            guard let self, !phase.isBusy else { return }
            unloadModel()
        }
    }

    private func dismissAfterResult() {
        dismissTask?.cancel()
        let request = epoch
        let delay = preferences.resultDisplaySeconds
        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, epoch == request, !phase.isBusy else { return }
            indicator?.hide()
        }
    }

}
