@preconcurrency import AVFoundation
import Foundation

/// A mute observation arrives after the click. Hold the intervening PCM in
/// memory until a second positive reading brackets it. Disk and live ASR
/// receive the very same decision. Never wait for Accessibility on the tap.
final class MeetingMicGate: @unchecked Sendable {
    typealias Output = (AVAudioPCMBuffer) -> Void
    private struct Packet {
        let buffer: AVAudioPCMBuffer
        let end: TimeInterval
        let output: Output
    }

    private let lock = NSLock()
    private var pending: [Packet] = []
    private var openSince: TimeInterval?
    private var lastReading: TimeInterval?
    static let freshness: TimeInterval = 1

    /// `sampledAt` precedes the UI read. Samples captured while the read
    /// completes wait for a later observation too.
    func observe(_ state: MeetingMicState, sampledAt: TimeInterval, now: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        let fresh = now - sampledAt <= Self.freshness
        guard state == .unmuted && fresh else { closeLocked(); return }
        if let lastReading, now - lastReading <= Self.freshness {
            let count = pending.prefix { $0.end <= sampledAt }.count
            for packet in pending.prefix(count) { packet.output(packet.buffer) }
            pending.removeFirst(count)
        } else {
            closeLocked()
            openSince = now
        }
        lastReading = now
    }

    func receive(_ buffer: AVAudioPCMBuffer, now: TimeInterval, output: @escaping Output) {
        lock.lock()
        defer { lock.unlock() }
        let start = now - Double(buffer.frameLength) / buffer.format.sampleRate
        guard let openSince, let lastReading, now - lastReading <= Self.freshness,
              start >= openSince, pending.count < 256, let copy = TrackWriter.copy(buffer) else {
            // Maintain write order even if a route changes or a read stalls.
            discardPending()
            if let silent = AudioLevel.silence(like: buffer) { output(silent) }
            return
        }
        pending.append(Packet(buffer: copy, end: now, output: output))
    }

    /// Called before draining the writer on stop, at a route change, or on pause.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func closeLocked() {
        openSince = nil
        lastReading = nil
        discardPending()
    }

    private func discardPending() {
        for packet in pending {
            if let silent = AudioLevel.silence(like: packet.buffer) { packet.output(silent) }
        }
        pending.removeAll(keepingCapacity: true)
    }
}
