import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// Read-only metering directly from a physical Core Audio input device.
///
/// Metering must not create an AVAudioEngine or set its I/O unit's device ID:
/// some Mac routes refuse that operation with OSStatus -10851 even when the
/// microphone works. The device's HAL IOProc exposes input samples without
/// configuring a new playback engine. This object is only for the optional
/// dashboard; recording is entirely independent.
final class HALInputLevelMeter: @unchecked Sendable {
    enum Failure: LocalizedError {
        case cannotReadFormat(OSStatus)
        case unsupportedFormat
        case cannotAttach(OSStatus)
        case cannotStart(OSStatus)

        var errorDescription: String? {
            switch self {
            case .cannotReadFormat(let status):
                return "Cannot read microphone stream format (Core Audio \(status))"
            case .unsupportedFormat:
                return "Microphone stream format cannot be measured"
            case .cannotAttach(let status):
                return "Cannot attach microphone level meter (Core Audio \(status))"
            case .cannotStart(let status):
                return "Cannot start microphone level meter (Core Audio \(status))"
            }
        }
    }

    private let deviceID: AudioObjectID
    private let queue = DispatchQueue(label: "mywio.audio.input-meter")
    private let level = OSAllocatedUnfairLock(initialState: Float(0))
    private var procID: AudioDeviceIOProcID?

    init(deviceID: AudioObjectID) {
        self.deviceID = deviceID
    }

    var peak: Float { level.withLock { $0 } }

    func start() throws {
        guard procID == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let readStatus = AudioObjectGetPropertyData(
            deviceID, &address, 0, nil, &size, &stream)
        guard readStatus == noErr else {
            throw Failure.cannotReadFormat(readStatus)
        }
        guard stream.mFormatID == kAudioFormatLinearPCM,
              stream.mSampleRate > 0,
              stream.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &stream),
              format.commonFormat == .pcmFormatFloat32
                || format.commonFormat == .pcmFormatInt16
                || format.commonFormat == .pcmFormatInt32
        else { throw Failure.unsupportedFormat }

        // The callback uses the HAL-owned buffer only until it returns.
        // Never write to it, retain it, or touch AppKit from this queue.
        var created: AudioDeviceIOProcID?
        let attachStatus = AudioDeviceCreateIOProcIDWithBlock(
            &created, deviceID, queue
        ) { [weak self] _, inputData, _, _, _ in
            guard let self,
                  let buffer = AVAudioPCMBuffer(
                      pcmFormat: format,
                      bufferListNoCopy: inputData,
                      deallocator: nil),
                  let value = AudioLevel.peak(of: buffer)
            else { return }
            self.level.withLock { $0 = value }
        }
        guard attachStatus == noErr, let created else {
            throw Failure.cannotAttach(attachStatus)
        }
        let startStatus = AudioDeviceStart(deviceID, created)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, created)
            throw Failure.cannotStart(startStatus)
        }
        procID = created
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(deviceID, procID)
        AudioDeviceDestroyIOProcID(deviceID, procID)
        self.procID = nil
        level.withLock { $0 = 0 }
    }

    deinit {
        stop()
    }
}
