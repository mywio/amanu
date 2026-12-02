import AppKit
@preconcurrency import AVFoundation

/// A dictation owns its settings and destination from start to finish. A new
/// request invalidates every asynchronous result from the previous one.
@MainActor
final class DictationCoordinator {
    private let capture: DictationAudioCapture
    private let transcriber: DictationTranscriber
    private let delivery: DictationTextDelivery
    private let shortcut = DictationShortcut()
    private let cancelShortcut = DictationShortcut()
    private let indicator = DictationIndicator()
    private let preview = DictationIndicator()
    private var preferences = DictationSettings.defaults
    private var sessionSettings = DictationSettings.defaults
    private var target: DictationTextDelivery.Target?
    private var task: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var ticker: Timer?
    private var settingsObserver: DictationObservation?
    private var epoch: UInt64 = 0
    private var running = false
    private var recordingShortcut = false
    private var shortcutHeld = false
    private var startedFromHoldShortcut = false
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
         delivery: DictationTextDelivery = .init()) {
        self.capture = capture
        self.transcriber = transcriber
        self.delivery = delivery
        shortcut.onPress = { [weak self] in self?.shortcutPressed() }
        shortcut.onRelease = { [weak self] in self?.shortcutReleased() }
        cancelShortcut.onPress = { [weak self] in self?.cancel() }
        indicator.onStop = { [weak self] in self?.stop() }
        indicator.onCancel = { [weak self] in self?.cancel() }
        indicator.onMove = { [weak self] position in self?.savePosition(position) }
        preview.onMove = { [weak self] position in self?.savePosition(position) }
        preview.onCancel = { [weak self] in self?.preview.hide() }
        preview.onStop = { [weak self] in self?.preview.hide() }
    }

    func activate() {
        guard !running else { return }
        running = true
        settingsObserver = DictationObservation(name: .dictationSettingsChanged) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadSettings() }
        }
        reloadSettings()
    }

    func shutdown() {
        running = false
        cancel(showMessage: false)
        shortcut.unregister()
        cancelShortcut.unregister()
        preview.hide()
        settingsObserver = nil
    }

    func reloadSettings() {
        do {
            let next = try DictationSettingsStore.read()
            let changedShortcut = next.shortcut != preferences.shortcut
                || next.cancelShortcut != preferences.cancelShortcut
                || next.shortcutMode != preferences.shortcutMode
            let changedRecognition = next.model != preferences.model || next.language != preferences.language
                || next.microphoneUID != preferences.microphoneUID
            preferences = next
            if phase.isBusy && (!next.enabled || changedShortcut || changedRecognition) {
                cancel(showMessage: false)
            }
            if changedRecognition && !phase.isBusy { unloadModel() }
            if !phase.isBusy || changedShortcut { registerShortcuts() }
            if indicator.isVisible { present() }
            if preview.isVisible { showPreview() }
            if !phase.isBusy { onStateChange?(phase, message) }
        } catch {
            cancel(showMessage: false)
            preferences.enabled = false
            shortcut.unregister()
            cancelShortcut.unregister()
            setStatus(.failed, localised("Cannot read dictation settings: ", "Не удалось прочитать настройки диктовки: ")
                + String(describing: error), showIndicator: false)
        }
    }

    func suspendShortcuts(_ suspended: Bool) {
        recordingShortcut = suspended
        if suspended {
            cancel(showMessage: false)
            shortcut.unregister()
            cancelShortcut.unregister()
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
            onOpenSettings?()
            return
        }
        guard isMeetingRecording?() != true else {
            setStatus(.failed, localised("Finish the meeting recording before dictating.",
                                        "Завершите запись встречи перед диктовкой."))
            return
        }
        preview.hide()
        dismissTask?.cancel()
        idleTask?.cancel()
        lastText = nil
        sessionSettings = preferences
        startedFromHoldShortcut = fromShortcut && preferences.shortcutMode == .hold
        target = delivery.captureTarget()
        epoch &+= 1
        let request = epoch
        let settings = sessionSettings
        let previousRelease = releaseTask
        setStatus(.preparing, localised("Preparing local model…", "Подготовка локальной модели…"))
        task = Task { [weak self] in
            guard let self else { return }
            do {
                if let previousRelease { await previousRelease.value }
                try check(request)
                try DictationTranscriber.validate(language: DictationTranscriber.normalizedLanguage(settings.language),
                                                 for: settings.model)
                guard await microphoneAccess() else {
                    throw DictationSettings.Invalid(description: localised(
                        "Allow Amanu in System Settings → Privacy & Security → Microphone.",
                        "Разрешите микрофон для Amanu в настройках конфиденциальности macOS."))
                }
                try check(request)
                try await transcriber.prepare(model: settings.model)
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
                try capture.start(settings: settings)
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Amanu is listening for dictation")
                setStatus(.listening, localised("Listening", "Слушаю"))
                startTimer()
            } catch is CancellationError {
                if epoch == request { cancel(showMessage: false) }
            } catch {
                if epoch == request { fail(error) }
            }
        }
    }

    func stop() {
        guard phase == .listening else { return }
        ticker?.invalidate()
        ticker = nil
        let samples = capture.stop()
        finishCapture()
        if let error = capture.failure { fail(error); return }
        let settings = sessionSettings
        _ = playCue(settings.stopSound, settings: settings)
        let request = epoch
        let destination = target
        setStatus(.processing, localised("Transcribing locally…", "Локальная расшифровка…"))
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await transcriber.transcribe(
                    samples: samples, model: settings.model, language: settings.language)
                try check(request)
                if text.isEmpty {
                    setStatus(.completed, localised("No speech detected", "Речь не обнаружена"))
                } else if let destination {
                    let result = delivery.deliver(text, mode: settings.outputMode, target: destination)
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
        unloadModel()
        phase = .idle
        message = showMessage ? localised("Dictation cancelled", "Диктовка отменена") : ""
        indicator.hide()
        onStateChange?(phase, message)
    }

    /// Opening an actual meeting takes precedence over optional dictation.
    /// The microphone is stopped synchronously before the meeting opens it.
    func meetingWillStart() {
        if phase == .preparing || phase == .listening { cancel() }
        preview.hide()
    }

    func prepareModel() {
        guard !phase.isBusy else { return }
        startedFromHoldShortcut = false
        idleTask?.cancel()
        dismissTask?.cancel()
        epoch &+= 1
        let request = epoch
        let model = preferences.model
        let previousRelease = releaseTask
        setStatus(.preparing, localised("Preparing local model…", "Подготовка локальной модели…"))
        task = Task { [weak self] in
            guard let self else { return }
            do {
                if let previousRelease { await previousRelease.value }
                try check(request)
                try await transcriber.prepare(model: model)
                try check(request)
                setStatus(.completed, localised("Local model ready", "Локальная модель готова"))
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
        preview.show(phase: .listening, message: localised("Drag to position", "Перетащите индикатор"),
                     elapsed: 12, level: 0.55, settings: preferences)
        // Preview stays until dismissed so positioning does not race a timer.
    }

    func hidePreview() { preview.hide() }

    private func registerShortcuts() {
        guard running, !recordingShortcut, preferences.enabled else {
            shortcut.unregister()
            cancelShortcut.unregister()
            return
        }
        do {
            try shortcut.register(preferences.shortcut)
            try cancelShortcut.register(preferences.cancelShortcut)
        } catch {
            shortcut.unregister()
            cancelShortcut.unregister()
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
        self.phase = phase
        self.message = message
        if showIndicator { present() }
        onStateChange?(phase, message)
    }

    private func present() {
        indicator.show(phase: phase, message: message, elapsed: capture.elapsedSeconds,
                       level: capture.level, settings: preferences)
    }

    private func check(_ request: UInt64) throws {
        try Task.checkCancellation()
        guard epoch == request, running else { throw CancellationError() }
    }

    private func microphoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    @discardableResult
    private func playCue(_ name: String, settings: DictationSettings) -> Double {
        guard settings.audioCuesEnabled, settings.cueVolume > 0,
              let sound = NSSound(named: NSSound.Name(name)) else { return 0 }
        cue?.stop()
        sound.volume = Float(settings.cueVolume)
        cue = sound
        sound.play()
        return max(0, sound.duration)
    }

    private func savePosition(_ position: DictationIndicatorPosition) {
        do {
            var settings = try DictationSettingsStore.read()
            settings.indicatorPlacement = .custom
            settings.indicatorPosition = position
            settings.indicatorDisplayID = position.displayID
            try DictationSettingsStore.save(settings)
        } catch {
            // A failed preference write must not move a live capture out of
            // its listening state and leave it running without a stop path.
            onStateChange?(phase, localised("Could not save indicator position: ",
                                           "Не удалось сохранить позицию индикатора: ")
                + String(describing: error))
        }
    }

    private func unloadModel() {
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
            indicator.hide()
        }
    }

}
