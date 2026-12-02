import AppKit
import CoreAudio
import Foundation
import Testing

@testable import amanu

struct MyWioAudioPolicyTests {
    @Test("Excluded microphone remains excluded and cannot be preferred")
    func excludedMicrophone() throws {
        let name = "mywio-audio-policy-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        AudioDevicePreferences.setPreferredInput("usb-123", defaults: defaults)
        #expect(AudioDevicePreferences.preferredInputUID(defaults: defaults) == "usb-123")
        AudioDevicePreferences.setInputExcluded("usb-123", true, defaults: defaults)
        #expect(AudioDevicePreferences.excludesInput("usb-123", defaults: defaults))
        #expect(AudioDevicePreferences.preferredInputUID(defaults: defaults) == nil)
        AudioDevicePreferences.setPreferredInput("usb-123", defaults: defaults)
        #expect(AudioDevicePreferences.preferredInputUID(defaults: defaults) == nil)
        AudioDevicePreferences.setInputExcluded("usb-123", false, defaults: defaults)
        #expect(!AudioDevicePreferences.excludesInput("usb-123", defaults: defaults))
        AudioDevicePreferences.setPreferredInput("usb-123", defaults: defaults)
        #expect(AudioDevicePreferences.preferredInputUID(defaults: defaults) == "usb-123")
    }

    @Test("Excluded output cannot be used as the monitoring destination")
    func excludedOutput() throws {
        let name = "mywio-audio-policy-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        AudioDevicePreferences.setMonitorOutput("headphones", defaults: defaults)
        AudioDevicePreferences.setOutputExcluded("headphones", true, defaults: defaults)
        #expect(AudioDevicePreferences.monitorOutputUID(defaults: defaults) == nil)
        #expect(AudioDevicePreferences.excludesOutput("headphones", defaults: defaults))
    }

    @Test("Preference wins over meeting app, excluded devices cannot win")
    func preferredAndExcludedRoute() {
        let builtIn = MicRoute.Device(id: 1, name: "Broken microphone")
        let usb = MicRoute.Device(id: 2, name: "Working USB microphone")
        let headset = MicRoute.Device(id: 3, name: "Headset")
        #expect(MicRoute.choose(
            callAppInputs: [builtIn], default: builtIn,
            preferred: usb, allowed: [usb, headset]) == usb)
        #expect(MicRoute.choose(
            callAppInputs: [builtIn, headset], default: builtIn,
            preferred: nil, allowed: [usb, headset]) == headset)
        #expect(MicRoute.choose(
            callAppInputs: [builtIn], default: builtIn,
            preferred: nil, allowed: [usb]) == usb)
        #expect(MicRoute.choose(
            callAppInputs: [builtIn], default: builtIn,
            preferred: nil, allowed: []) == nil)
    }
    @Test("Audio routing scrolls from the top and has no MyWio heading")
    @MainActor
    func audioDevicesLayout() throws {
        let pane = AudioDevicesPane()
        let scroll = try #require(pane.view as? NSScrollView)
        let form = try #require(scroll.documentView as? NSStackView)
        #expect(form.isFlipped, "The Audio Devices form must start at the top of the scroll view.")
        let header = try #require(form.arrangedSubviews.first as? NSStackView)
        let title = header.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }.first
        #expect(title == "Audio routing")
        #expect(form.edgeInsets.top > 0)
    }

    @Test("Recording start suspends preview controls and failure restores them")
    @MainActor
    func recordingSuspendsOptionalMeters() {
        let pane = AudioDevicesPane()
        #expect(!pane.isPreviewSuspended)
        pane.suspendForRecording()
        #expect(pane.isPreviewSuspended)
        // This can be an unsuccessful recording start. The UI must allow
        // another preview after the capture error has been handled.
        pane.recordingDidFinish()
        #expect(!pane.isPreviewSuspended)
    }

    @Test("Preview never explicitly rebinds the system default audio device")
    func monitoringDefaultDevicesDoNotRequireRebinding() {
        #expect(!InputDevicePreview.needsExplicitBinding(42, defaultDevice: 42))
        #expect(InputDevicePreview.needsExplicitBinding(42, defaultDevice: 99))
    }

    @Test("Internal Core Audio routing aggregates are not presented as devices")
    func internalAggregatesAreHidden() {
        #expect(AudioDevices.isInternalRoutingDevice(name: "CADefaultDeviceAggregate-15022-0"))
        #expect(AudioDevices.isInternalRoutingDevice(name: "VPAUAggregateAudioDevice-0x1234"))
        #expect(AudioDevices.isInternalRoutingDevice(name: "amanu-tap"))
        #expect(AudioDevices.isInternalRoutingDevice(name: "amanu-spike-tap"))
        #expect(!AudioDevices.isInternalRoutingDevice(name: "USB Headset"))
        #expect(!AudioDevices.isInternalRoutingDevice(name: "BlackHole 2ch"))
        #expect(!AudioDevices.isInternalRoutingDevice(name: "Aggregate Device"))
    }

}
