import AVFoundation
import CoreAudio
import Testing

@testable import amanu

struct HALMicrophoneCaptureTests {
    @Test("HAL accepts multichannel interfaces with discrete inputs", arguments: [UInt32(4), 16])
    func discreteInputs(channels: UInt32) throws {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        let format = try #require(HALMicrophoneCapture.usablePCM(&description))
        #expect(format.channelCount == channels)
        #expect(format.channelLayout?.channelCount == channels)
    }

    @Test("Non-default microphones use HAL without changing the macOS default")
    func selectsNativePath() {
        #expect(HALMicrophoneCapture.shouldUseHAL(selected: 42, systemDefault: 7))
        #expect(!HALMicrophoneCapture.shouldUseHAL(selected: 42, systemDefault: 42))
        #expect(HALMicrophoneCapture.shouldUseHAL(selected: 42, systemDefault: nil))
    }

    @Test("Mono output follows native device rate at start and fixed file rate at restart")
    func preservesTrackRate() throws {
        let native = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let first = try #require(
            HALMicrophoneCapture.monoOutputFormat(from: native, existingSampleRate: nil)
        )
        #expect(first.sampleRate == 48_000)
        #expect(first.channelCount == 1)
        #expect(first.commonFormat == .pcmFormatFloat32)
        #expect(!first.isInterleaved)

        let resumed = try #require(
            HALMicrophoneCapture.monoOutputFormat(
                from: native, existingSampleRate: 16_000)
        )
        #expect(resumed.sampleRate == 16_000)
        #expect(resumed.channelCount == 1)
        #expect(HALMicrophoneCapture.monoOutputFormat(
            from: native, existingSampleRate: 0) == nil)
    }

    @Test("A HAL input with no callbacks is restarted, even if the previous route had data")
    func detectsHALStall() {
        let start = Date(timeIntervalSince1970: 100)
        let lastOnOlderRoute = Date(timeIntervalSince1970: 90)
        #expect(!MicRecorder.halStreamStalled(
            attachedAt: start, lastBufferAt: nil,
            now: start.addingTimeInterval(15)))
        #expect(MicRecorder.halStreamStalled(
            attachedAt: start, lastBufferAt: nil,
            now: start.addingTimeInterval(21)))
        #expect(!MicRecorder.halStreamStalled(
            attachedAt: start, lastBufferAt: lastOnOlderRoute,
            now: start.addingTimeInterval(15)))
        #expect(!MicRecorder.halStreamStalled(
            attachedAt: start, lastBufferAt: start.addingTimeInterval(18),
            now: start.addingTimeInterval(25)))
    }

    @Test("Either native stereo microphone channel survives mono conversion", arguments: [0, 1])
    func coreAudioDownmix(activeChannel: Int) throws {
        let native = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let mono = try #require(
            HALMicrophoneCapture.monoOutputFormat(from: native, existingSampleRate: nil)
        )
        let converter = try #require(HALMicrophoneCapture.monoConverter(from: native, to: mono))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: native, frameCapacity: 1024))
        input.frameLength = 1024
        for index in 0..<1024 {
            input.floatChannelData![0][index] = activeChannel == 0 ? 0.5 : 0
            input.floatChannelData![1][index] = activeChannel == 1 ? 0.5 : 0
        }
        let output = try #require(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 1024))
        try converter.convert(to: output, from: input)
        #expect(output.frameLength > 0)
        #expect(output.format.channelCount == 1)
        #expect(try #require(AudioLevel.peak(of: output)) > 0.1)
    }
}
