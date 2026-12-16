@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// Captures the input stream of one specific Core Audio device.
///
/// Unlike AVAudioEngine.inputNode, a HAL IOProc does not inherit the default
/// microphone's client format. This matters when the default headset is at
/// 16 kHz but MyWio's preferred microphone is a 48 kHz MacBook input:
/// reassigning the input AudioUnit can leave the engine with mismatched buses
/// and installTap raises an uncaught Objective-C exception.
///
/// The device is read at its current virtual PCM format, downmixed and (when
/// resuming an existing recording) resampled to the track's fixed mono rate.
/// Only the normalized, owned buffer leaves this callback. Capture remains
/// independent of the optional live device preview and the system-audio tap.
final class HALMicrophoneCapture: @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case noInputStreams
        case multipleInputStreams(Int)
        case formatUnreadable(OSStatus)
        case unsupportedFormat
        case cannotConvert(AVAudioFormat, AVAudioFormat)
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)

        var description: String {
            switch self {
            case .noInputStreams:
                return "microphone exposes no Core Audio input stream"
            case .multipleInputStreams(let count):
                return "microphone has \(count) separate input streams; use a single-stream device or aggregate"
            case .formatUnreadable(let status):
                return "cannot read microphone HAL stream format (OSStatus \(status))"
            case .unsupportedFormat:
                return "microphone HAL input format is not supported PCM"
            case .cannotConvert(let source, let destination):
                return "cannot convert HAL microphone \(source) to \(destination)"
            case .ioProcCreationFailed(let status):
                return "cannot create HAL microphone capture callback (OSStatus \(status))"
            case .deviceStartFailed(let status):
                return "cannot start HAL microphone (OSStatus \(status))"
            }
        }
    }

    let deviceID: AudioObjectID
    let inputFormat: AVAudioFormat
    let monoFormat: AVAudioFormat

    private let converter: AVAudioConverter
    private let sink: @Sendable (AVAudioPCMBuffer) -> Void
    private let queue = DispatchQueue(label: "mywio.audio.hal-microphone")
    private let conversionFailures = OSAllocatedUnfairLock(initialState: 0)
    private var procID: AudioDeviceIOProcID?

    init(
        deviceID: AudioObjectID,
        existingSampleRate: Double?,
        sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        let native = try Self.deviceInputFormat(deviceID)
        guard let mono = Self.monoOutputFormat(
            from: native, existingSampleRate: existingSampleRate
        ) else {
            throw Failure.unsupportedFormat
        }
        guard let converter = Self.monoConverter(from: native, to: mono) else {
            throw Failure.cannotConvert(native, mono)
        }
        self.deviceID = deviceID
        self.inputFormat = native
        self.monoFormat = mono
        self.converter = converter
        self.sink = sink
    }

    /// Every capture callback for one AudioDevice runs serially on a dedicated
    /// dispatch queue. No playback device is opened or system default changed.
    func start() throws {
        guard procID == nil else { return }
        var created: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(
            &created, deviceID, queue
        ) { [weak self] _, inputData, _, _, _ in
            self?.process(inputData)
        }
        guard status == noErr, let created else {
            throw Failure.ioProcCreationFailed(status)
        }
        procID = created
        let startStatus = AudioDeviceStart(deviceID, created)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, created)
            procID = nil
            throw Failure.deviceStartFailed(startStatus)
        }
    }

    func stop() {
        guard let procID else { return }
        // Stop/destroy before the owner drains its TrackWriter or closes the
        // PCM file: a callback must never write after the file is released.
        AudioDeviceStop(deviceID, procID)
        AudioDeviceDestroyIOProcID(deviceID, procID)
        // The HAL may have scheduled its last callback before Stop returned.
        // Drain our serial callback queue before the owner closes the file.
        queue.sync {}
        self.procID = nil
    }

    deinit { stop() }

    private func process(_ borrowedData: UnsafePointer<AudioBufferList>) {
        guard borrowedData.pointee.mNumberBuffers > 0,
              let source = AVAudioPCMBuffer(
                  pcmFormat: inputFormat,
                  bufferListNoCopy: borrowedData,
                  deallocator: nil
              ),
              source.frameLength > 0
        else { return }

        let ratio = monoFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(
            (Double(source.frameLength) * ratio).rounded(.up)) + 256
        guard let mono = AVAudioPCMBuffer(
            pcmFormat: monoFormat, frameCapacity: capacity
        ) else { return }

        do {
            if inputFormat.sampleRate == monoFormat.sampleRate {
                try converter.convert(to: mono, from: source)
            } else {
                try Self.resample(source, to: mono, using: converter)
            }
            guard mono.frameLength > 0 else { return }
            // The normalized buffer owns its sample memory; HAL input is
            // borrowed only until AudioDeviceIOBlock returns.
            sink(mono)
        } catch {
            let count = conversionFailures.withLock { count -> Int in
                count += 1
                return count
            }
            if count <= 3 {
                FileHandle.standardError.write(Data(
                    "mic HAL: conversion failed: \(error)\n".utf8
                ))
            }
        }
    }

    private static func resample(
        _ source: AVAudioPCMBuffer,
        to output: AVAudioPCMBuffer,
        using converter: AVAudioConverter
    ) throws {
        final class Feed: @unchecked Sendable { var supplied = false }
        let feed = Feed()
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            guard !feed.supplied else {
                status.pointee = .noDataNow
                return nil
            }
            feed.supplied = true
            status.pointee = .haveData
            return source
        }
        if let conversionError { throw conversionError }
    }

    /// Preserve the existing AVAudioEngine path for system-default devices.
    static func shouldUseHAL(
        selected: AudioObjectID, systemDefault: AudioObjectID?
    ) -> Bool {
        selected != systemDefault
    }

    static func monoOutputFormat(
        from native: AVAudioFormat, existingSampleRate: Double?
    ) -> AVAudioFormat? {
        let rate = existingSampleRate ?? native.sampleRate
        guard rate > 0, native.sampleRate > 0, native.channelCount > 0 else {
            return nil
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: 1,
            interleaved: false
        )
    }

    static func monoConverter(from native: AVAudioFormat, to mono: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: native, to: mono) else { return nil }
        // The default remaps the first input channel and drops the rest.
        // Every microphone channel must contribute to the normalized stream.
        converter.downmix = true
        return converter
    }

    /// Device IOProcs see virtual stream formats (not physical wire formats).
    /// A multi-stream device requires an explicit mixing plan; reject it
    /// instead of silently discarding part of the audio.
    static func deviceInputFormat(_ device: AudioObjectID) throws -> AVAudioFormat {
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var bytes: UInt32 = 0
        let streamsSizeStatus = AudioObjectGetPropertyDataSize(
            device, &streamsAddress, 0, nil, &bytes)
        if streamsSizeStatus == noErr,
           bytes >= UInt32(MemoryLayout<AudioObjectID>.size) {
            var streams = [AudioObjectID](
                repeating: 0,
                count: Int(bytes) / MemoryLayout<AudioObjectID>.size
            )
            let status = AudioObjectGetPropertyData(
                device, &streamsAddress, 0, nil, &bytes, &streams)
            guard status == noErr else { throw Failure.formatUnreadable(status) }
            guard streams.count == 1 else {
                throw Failure.multipleInputStreams(streams.count)
            }
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let readStatus = AudioObjectGetPropertyData(
                streams[0], &address, 0, nil, &size, &asbd)
            if readStatus == noErr, let format = usablePCM(&asbd) {
                return format
            }
            // Some third-party drivers provide only the legacy selector.
        }

        var fallback = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(
            device, &fallback, 0, nil, &size, &asbd)
        guard status == noErr else { throw Failure.formatUnreadable(status) }
        guard let format = usablePCM(&asbd) else {
            throw Failure.unsupportedFormat
        }
        return format
    }

    private static func usablePCM(
        _ asbd: inout AudioStreamBasicDescription
    ) -> AVAudioFormat? {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0,
              (1...65535).contains(asbd.mChannelsPerFrame) else { return nil }
        let layout = asbd.mChannelsPerFrame > 2
            ? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | asbd.mChannelsPerFrame)
            : nil
        guard let format = AVAudioFormat(streamDescription: &asbd, channelLayout: layout) else { return nil }
        switch format.commonFormat {
        case .pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32:
            return format
        default:
            return nil
        }
    }
}
