import CoreAudio
import Foundation

/// The devices macOS is routing through, by name and by identity.
///
/// Asked at the moments where the answer is worth keeping — when capture
/// starts, and when the route changes under it — and, now that the mic track
/// follows a microphone rather than merely inheriting one, asked again
/// whenever something might have moved.
///
/// Read on demand rather than cached: every answer here is a fact about right
/// now, and a stale one is worse than the query it saved.
enum AudioDevices {
    static func defaultInput() -> AudioObjectID? {
        defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    }

    static func defaultOutput() -> AudioObjectID? {
        defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
    }

    static func defaultInputName() -> String? { name(of: defaultInput()) }

    static func defaultOutputName() -> String? { name(of: defaultOutput()) }

    static func name(of device: AudioObjectID?) -> String? {
        guard let device else { return nil }
        var address = propertyAddress(kAudioObjectPropertyName)
        // These properties follow Core Foundation's create rule — the string
        // comes back retained and is ours to release, which is what
        // takeRetainedValue does.
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value
        else { return nil }
        let name = value.takeRetainedValue() as String
        return name.isEmpty ? nil : name
    }

    /// Whether the device can record at all. Worth asking, because a process
    /// doing duplex I/O — anything with voice processing on, amanu included —
    /// lists its *output* device among the devices it is running input on, and
    /// a speaker is not a microphone.
    static func hasInput(_ device: AudioObjectID) -> Bool {
        channels(of: device, scope: kAudioObjectPropertyScopeInput) > 0
    }

    /// Stable device identity. AudioObjectIDs can change after a reconnect.
    struct Descriptor {
        let id: AudioObjectID
        let uid: String
        let name: String
        let inputChannels: Int
        let outputChannels: Int

        var isInput: Bool { inputChannels > 0 }
        var isOutput: Bool { outputChannels > 0 }
    }

    /// Filter only system-created, short-lived routing aggregates. They can
    /// advertise both input and output channels and their AudioObjectIDs
    /// change across sessions, so offering them as permanent preferences
    /// makes device routing unpredictable. User-created aggregate devices,
    /// BlackHole, Loopback and other virtual interfaces stay selectable.
    static func isInternalRoutingDevice(name: String) -> Bool {
        name.hasPrefix("CADefaultDeviceAggregate")
            || name.hasPrefix("VPAUAggregateAudioDevice")
            || name == "amanu-tap"
            || name == "amanu-spike-tap"
    }

    /// Enumerate all attached input/output devices, including excluded ones
    /// so they remain visible and can be enabled again from the GUI.
    static func all() -> [Descriptor] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size >= UInt32(MemoryLayout<AudioObjectID>.size) else { return [] }
        var ids = [AudioObjectID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else { return [] }

        return ids.compactMap { id -> Descriptor? in
            guard let uid = uid(of: id), let name = name(of: id),
                  !isInternalRoutingDevice(name: name) else { return nil }
            return Descriptor(
                id: id, uid: uid, name: name,
                inputChannels: channels(of: id, scope: kAudioObjectPropertyScopeInput),
                outputChannels: channels(of: id, scope: kAudioObjectPropertyScopeOutput))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func uid(of device: AudioObjectID) -> String? {
        stringProperty(kAudioDevicePropertyDeviceUID, of: device)
    }

    static func device(withUID uid: String) -> Descriptor? {
        all().first { $0.uid == uid }
    }

    static func hasOutput(_ device: AudioObjectID) -> Bool {
        channels(of: device, scope: kAudioObjectPropertyScopeOutput) > 0
    }

    /// A safe fallback that never returns a microphone excluded by MyWio.
    static func allowedInput(excluding refused: Set<AudioObjectID> = []) -> AudioObjectID? {
        let inputs = all().filter {
            $0.isInput && !AudioDevicePreferences.excludesInput($0.uid)
                && !refused.contains($0.id)
        }
        if let system = defaultInput(), inputs.contains(where: { $0.id == system }) {
            return system
        }
        return inputs.first?.id
    }

    private static func stringProperty(
        _ selector: AudioObjectPropertySelector, of device: AudioObjectID
    ) -> String? {
        var address = propertyAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    // MARK: -

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func defaultDevice(
        _ selector: AudioObjectPropertySelector
    ) -> AudioObjectID? {
        var address = propertyAddress(selector)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        ) == noErr, device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return device
    }

    private static func channels(
        of device: AudioObjectID, scope: AudioObjectPropertyScope
    ) -> Int {
        var address = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0
        else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer) == noErr
        else { return 0 }
        let list = buffer.assumingMemoryBound(to: AudioBufferList.self)
        return Int(UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + $1.mNumberChannels })
    }
}
