@preconcurrency import AVFoundation
import Foundation
import os.lock

/// A tiny boundary between Core Audio's borrowed callback memory and live ASR.
/// It does no asynchronous work itself: an installed sink receives an owned
/// copy and is responsible for enqueueing it without blocking.
final class LiveAudioBufferRelay: @unchecked Sendable {
    /// A nil packet closes the current utterance in the same FIFO as its audio.
    typealias Sink = @Sendable (AVAudioPCMBuffer?) -> Void

    private struct State {
        var sink: Sink?
        var paused = false
        var generation: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isPaused: Bool {
        get { state.withLock { $0.paused } }
        set {
            state.withLock { state in
                guard state.paused != newValue else { return }
                state.paused = newValue
                state.generation &+= 1
                if newValue { state.sink?(nil) }
            }
        }
    }

    func install(_ sink: Sink?) {
        state.withLock {
            $0.generation &+= 1
            $0.sink = sink
        }
    }

    /// Returns false when forwarding is disabled or the buffer cannot be
    /// copied. Callers intentionally ignore that result: recording is the
    /// authoritative operation and live preview is best-effort.
    @discardableResult
    func forward(_ buffer: AVAudioPCMBuffer) -> Bool {
        let generation = state.withLock { $0.paused || $0.sink == nil ? nil : $0.generation }
        guard let generation, let owned = Self.ownedCopy(of: buffer) else { return false }
        return state.withLock { state in
            guard state.generation == generation, let sink = state.sink else { return false }
            sink(owned)
            return true
        }
    }

    private static func ownedCopy(of source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else { return nil }
        copy.frameLength = source.frameLength

        let input = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard input.count == output.count else { return nil }

        for index in input.indices {
            let bytes = Int(input[index].mDataByteSize)
            guard let from = input[index].mData, let to = output[index].mData,
                  bytes <= Int(output[index].mDataByteSize)
            else { return nil }
            memcpy(to, from, bytes)
            output[index].mDataByteSize = UInt32(bytes)
        }
        return copy
    }
}
