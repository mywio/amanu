import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// A device's live signal meter, with optional low-gain listening.
///
/// Starting meters only uses a HAL IOProc. The heavyweight AVAudioEngine is
/// constructed *only* when listening is explicitly enabled. Recording never
/// depends on either feature; failure to monitor cannot stop a meeting.
final class InputDevicePreview: @unchecked Sendable {
    enum PreviewError: LocalizedError {
        case noOutputSelected
        case inputBinding(Error)
        case outputBinding(Error)
        case invalidFormat
        case engineStart(Error)
        case meterRecoveryFailed(listening: Error, meter: Error)

        var errorDescription: String? {
            switch self {
            case .noOutputSelected:
                return "Choose a monitoring output first"
            case .inputBinding(let error):
                return "Cannot route listening microphone: \(error.localizedDescription)"
            case .outputBinding(let error):
                return "Cannot route monitoring output: \(error.localizedDescription)"
            case .invalidFormat:
                return "Microphone has no usable preview format"
            case .engineStart(let error):
                return "Cannot start live listening: \(error.localizedDescription)"
            case .meterRecoveryFailed(let listening, let meter):
                return "Listening failed (\(listening.localizedDescription)), and "
                    + "the level meter could not restart (\(meter.localizedDescription))"
            }
        }
    }

    private let level = OSAllocatedUnfairLock(initialState: Float(0))
    private var meter: HALInputLevelMeter?
    private var engine: AVAudioEngine?
    private var inputID: AudioObjectID?
    private var outputID: AudioObjectID?
    private(set) var listening = false

    var peak: Float {
        if let meter { return meter.peak }
        return level.withLock { $0 }
    }

    var isMetering: Bool { meter != nil || engine != nil }

    static func needsExplicitBinding(_ requested: AudioObjectID,
                                     defaultDevice: AudioObjectID?) -> Bool {
        requested != defaultDevice
    }

    func start(inputID: AudioObjectID, outputID: AudioObjectID?) throws {
        stop()
        self.inputID = inputID
        self.outputID = outputID
        try startMeter()
    }

    private func startMeter() throws {
        guard let inputID else { return }
        let next = HALInputLevelMeter(deviceID: inputID)
        try next.start()
        meter = next
    }

    /// No audio is played until requested by the person using the GUI.
    /// If AVAudioEngine refuses a route, restore the standalone meter rather
    /// than declaring a perfectly good physical microphone broken.
    func setListening(_ enable: Bool) throws {
        guard enable != listening else { return }
        if !enable {
            stopEngine()
            listening = false
            try startMeter()
            return
        }
        guard let inputID, let outputID else { throw PreviewError.noOutputSelected }
        meter?.stop()
        meter = nil

        do {
            try startEngine(inputID: inputID, outputID: outputID)
            listening = true
        } catch {
            let original = error
            do {
                try startMeter()
            } catch {
                throw PreviewError.meterRecoveryFailed(
                    listening: original, meter: error)
            }
            throw original
        }
    }

    private func startEngine(inputID: AudioObjectID, outputID: AudioObjectID) throws {
        let next = AVAudioEngine()
        let input = next.inputNode

        // AVAudioEngine inherits default devices itself. Asking Core Audio to
        // bind the default again can fail with kAudioUnitErr_InvalidPropertyValue
        // (-10851). Do not call setDeviceID unless this is a non-default route.
        if Self.needsExplicitBinding(inputID, defaultDevice: AudioDevices.defaultInput()) {
            do { try input.auAudioUnit.setDeviceID(inputID) }
            catch { throw PreviewError.inputBinding(error) }
        }
        if Self.needsExplicitBinding(outputID, defaultDevice: AudioDevices.defaultOutput()) {
            do { try next.outputNode.auAudioUnit.setDeviceID(outputID) }
            catch { throw PreviewError.outputBinding(error) }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            throw PreviewError.invalidFormat
        }

        next.connect(input, to: next.mainMixerNode, format: format)
        next.mainMixerNode.outputVolume = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak self] buffer, _ in
            guard let self, let value = AudioLevel.peak(of: buffer) else { return }
            self.level.withLock { $0 = value }
        }
        do {
            try next.start()
        } catch {
            input.removeTap(onBus: 0)
            throw PreviewError.engineStart(error)
        }
        engine = next
        next.mainMixerNode.outputVolume = 0.15
    }

    private func stopEngine() {
        engine?.mainMixerNode.outputVolume = 0
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        level.withLock { $0 = 0 }
    }

    func stop() {
        listening = false
        stopEngine()
        meter?.stop()
        meter = nil
        inputID = nil
        outputID = nil
    }

    deinit {
        engine?.stop()
        meter?.stop()
    }
}
