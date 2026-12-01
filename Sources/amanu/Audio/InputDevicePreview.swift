import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// Optional live preview for a physical input. It NEVER writes audio to disk.
/// Each monitor has its own engine so every attached microphone can display
/// a real meter, even while the recorder uses a different microphone.
///
/// Audio playback is opt-in, at a low gain, and uses a user-selected output.
/// A failed preview must not affect Amanu's authoritative recording engine.
final class InputDevicePreview: @unchecked Sendable {
    private let level = OSAllocatedUnfairLock(initialState: Float(0))
    private var engine: AVAudioEngine?
    private(set) var listening = false

    var peak: Float { level.withLock { $0 } }

    func start(inputID: AudioObjectID, outputID: AudioObjectID?) throws {
        stop()
        let next = AVAudioEngine()
        let input = next.inputNode
        try input.auAudioUnit.setDeviceID(inputID)
        if let outputID {
            try next.outputNode.auAudioUnit.setDeviceID(outputID)
        }
        let format = input.outputFormat(forBus: 0)
        next.connect(input, to: next.mainMixerNode, format: format)
        next.mainMixerNode.outputVolume = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak self] buffer, _ in
            guard let self, let measured = AudioLevel.peak(of: buffer) else { return }
            self.level.withLock { $0 = measured }
        }
        do {
            try next.start()
            engine = next
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    func setListening(_ newValue: Bool) {
        listening = newValue
        // 15% by default: headphone-only preview, not a substitute for a
        // volume control. Never enable this without an explicit UI action.
        engine?.mainMixerNode.outputVolume = newValue ? 0.15 : 0
    }

    func stop() {
        listening = false
        engine?.mainMixerNode.outputVolume = 0
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        level.withLock { $0 = 0 }
    }

    deinit {
        // A detached view must not leave the microphone running.
        engine?.stop()
    }
}
