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
        let format = try inputFormat()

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

    /// The HAL supplies IOProc buffers in the stream's *virtual* format.
    /// Prefer the stream property rather than the older device-level alias,
    /// which is not implemented consistently across audio drivers.
    private func inputFormat() throws -> AVAudioFormat {
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var listSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            deviceID, &streamsAddress, 0, nil, &listSize)
        if sizeStatus == noErr && listSize >= UInt32(MemoryLayout<AudioObjectID>.size) {
            var streams = [AudioObjectID](
                repeating: 0, count: Int(listSize) / MemoryLayout<AudioObjectID>.size)
            let listStatus = AudioObjectGetPropertyData(
                deviceID, &streamsAddress, 0, nil, &listSize, &streams)
            if listStatus == noErr {
                for streamID in streams {
                    var address = AudioObjectPropertyAddress(
                        mSelector: kAudioStreamPropertyVirtualFormat,
                        mScope: kAudioObjectPropertyScopeGlobal,
                        mElement: kAudioObjectPropertyElementMain
                    )
                    var asbd = AudioStreamBasicDescription()
                    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    if AudioObjectGetPropertyData(
                        streamID, &address, 0, nil, &size, &asbd) == noErr,
                       let format = Self.measurableFormat(&asbd) {
                        return format
                    }
                }
            }
        }

        // Some third-party audio drivers expose only the legacy device
        // stream-format selector. Keep this as a compatibility fallback.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(
            deviceID, &address, 0, nil, &size, &asbd)
        guard status == noErr else { throw Failure.cannotReadFormat(status) }
        guard let format = Self.measurableFormat(&asbd) else {
            throw Failure.unsupportedFormat
        }
        return format
    }

    private static func measurableFormat(
        _ description: inout AudioStreamBasicDescription
    ) -> AVAudioFormat? {
        guard description.mFormatID == kAudioFormatLinearPCM,
              description.mSampleRate > 0,
              description.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &description)
        else { return nil }
        switch format.commonFormat {
        case .pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32:
            return format
        default:
            return nil
        }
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
