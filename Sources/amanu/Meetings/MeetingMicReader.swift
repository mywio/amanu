import AppKit
import ApplicationServices
import Foundation

/// Targets the application(s) attributed to this recording, including helper
/// bundle IDs reported by Core Audio. A calendar URL can identify an already
/// muted call whose client released its input device.
struct MeetingMicTarget: Equatable, Sendable {
    struct App: Hashable, Sendable {
        let pid: pid_t
        let native: MeetingClient?
    }

    let bundles: Set<String>
    let linkClient: MeetingClient?

    init?(families: [String], link: String?, probeBrowser: Bool = false) {
        let client = link.flatMap(URL.init(string:)).flatMap(MeetingClient.web)
        let native = ["com.microsoft.teams", "com.microsoft.teams2", "com.tinyspeck.slackmacgap"]
        let browsers = MicActivityMonitor.browserBundles.filter { !$0.hasSuffix(".helper") && $0 != "com.apple.WebKit.GPU" }
        let includeBrowsers = client != nil || probeBrowser
        let known = includeBrowsers ? native + browsers : native
        var ids = Set(known.filter { id in
            families.contains { $0 == id || $0.hasPrefix(id + ".") }
        })
        if ids.contains("com.microsoft.teams") { ids.insert("com.microsoft.teams2") }
        if includeBrowsers, families.contains("com.apple.WebKit.GPU") { ids.insert("com.apple.Safari") }
        if ids.isEmpty, families.isEmpty, let client {
            ids = Set(browsers + native.filter { MeetingClient.native($0) == client })
        }
        guard !ids.isEmpty else { return nil }
        bundles = ids
        linkClient = client
    }

    @MainActor func runningApps() -> Set<App> {
        Set(NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier, bundles.contains(id) else { return nil }
            return App(pid: app.processIdentifier, native: MeetingClient.native(id))
        })
    }
}

/// All potentially blocking cross-process reads are isolated from both the
/// capture callback and the main actor. No actions are sent to other apps.
actor MeetingMicReader {
    struct Reading: Sendable {
        let state: MeetingMicState
        let sampledAt: TimeInterval
    }

    private struct Controls {
        let microphone: AXUIElement
        let leave: AXUIElement
        let document: AXUIElement?
        let url: URL?
        let client: MeetingClient
    }

    typealias Attribute = @Sendable (AXUIElement, String) -> CFTypeRef?
    private let attribute: Attribute
    private let trusted: @Sendable () -> Bool

    init(attribute: @escaping Attribute = MeetingMicReader.systemAttribute,
         trusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() }) {
        self.attribute = attribute
        self.trusted = trusted
    }

    private var accessibilityRequested: Set<pid_t> = []
    private var cached: Controls?
    private var cachedApps: Set<MeetingMicTarget.App> = []
    private var windowRoots: [AXUIElement] = []
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func read(apps: Set<MeetingMicTarget.App>, link: MeetingClient?) -> Reading {
        let unknown = Reading(state: .unverified, sampledAt: now)
        guard trusted(), !apps.isEmpty else { cached = nil; return unknown }
        var roots: [(AXUIElement, MeetingClient?)] = []
        for app in apps.sorted(by: { $0.pid < $1.pid }) {
            let element = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(element, 0.08)
            if accessibilityRequested.insert(app.pid).inserted {
                // Electron clients may expose only the window shell until an
                // assistive client requests their accessibility tree.
                AXUIElementSetAttributeValue(element, (app.native == nil ? "AXEnhancedUserInterface" : "AXManualAccessibility") as CFString, kCFBooleanTrue)
            }
            guard let windows = attribute(element, kAXWindowsAttribute) as? [AXUIElement] else {
                cached = nil
                return unknown
            }
            roots += windows.map { ($0, app.native) }
        }
        let windows = roots.map { $0.0 }
        if let cached, cachedApps == apps,
           windows.count == windowRoots.count,
           zip(windows, windowRoots).allSatisfy({ CFEqual($0.0, $0.1) }),
           let reading = verify(cached) { return reading }
        cached = nil
        var found: [Controls] = []
        var budget = 2200
        let deadline = now + MeetingMicGate.freshness * 0.7
        for (window, native) in roots {
            guard discover(window, native: native, link: link, budget: &budget,
                           deadline: deadline, found: &found) else { return unknown }
        }
        guard found.count == 1, let controls = found.first, let reading = verify(controls) else { return unknown }
        cached = controls
        cachedApps = apps
        windowRoots = windows
        return reading
    }

    private func verify(_ controls: Controls) -> Reading? {
        let sampledAt = now
        if let doc = controls.document, documentURL(doc) != controls.url { return nil }
        guard labels(controls.leave).contains(where: controls.client.isLeaveControl),
              let state = state(controls.microphone, client: controls.client) else { return nil }
        return Reading(state: state, sampledAt: sampledAt)
    }

    private func discover(_ root: AXUIElement, native: MeetingClient?, link: MeetingClient?,
                          budget: inout Int, deadline: TimeInterval, found: inout [Controls]) -> Bool {
        // Keep each document's evidence separate. A preview tab's mic button
        // and a different tab's Leave button cannot establish a live call.
        struct Scope {
            let client: MeetingClient
            let document: AXUIElement?
            let url: URL?
            var microphones: [AXUIElement] = []
            var leave: AXUIElement?
        }
        var scopes = native.map { [Scope(client: $0, document: nil, url: nil)] } ?? []
        var queue: [(AXUIElement, Int?)] = [(root, scopes.isEmpty ? nil : 0)]
        var index = 0
        while index < queue.count {
            guard now < deadline else { return false }
            let (node, inheritedScope) = queue[index]
            var scope = inheritedScope
            index += 1
            guard let role = attribute(node, kAXRoleAttribute) as? String else { continue }
            if native == nil, role == "AXWebArea" {
                if let url = documentURL(node), let client = MeetingClient.web(url),
                   link == nil || client == link {
                    scope = scopes.count
                    scopes.append(Scope(client: client, document: node, url: url))
                } else {
                    // A supported call can be embedded in an unrelated document.
                    // Never share microphone and leave evidence across frames.
                    scope = nil
                }
            }
            if let scope, role == kAXButtonRole || role == kAXCheckBoxRole {
                let client = scopes[scope].client
                let titles = labels(node)
                if titles.contains(where: client.isLeaveControl) { scopes[scope].leave = node }
                if state(node, client: client, labels: titles) != nil { scopes[scope].microphones.append(node) }
                continue
            }
            // Skip chat content, participant lists and editable text.
            if ["AXStaticText", "AXTextArea", "AXTextField", "AXList", "AXTable", "AXOutline",
                "AXImage", "AXLink", "AXMenu", "AXMenuBar"].contains(role) { continue }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                guard budget > 0, children.count <= 16_384 - (queue.count - index) else { return false }
                budget -= 1
                queue += children.map { ($0, scope) }
            }
        }
        for scope in scopes {
            guard let leave = scope.leave else { continue }
            guard scope.microphones.count == 1, let mic = scope.microphones.first else { return false }
            found.append(Controls(microphone: mic, leave: leave, document: scope.document,
                                  url: scope.url, client: scope.client))
        }
        return true
    }

    private func documentURL(_ node: AXUIElement) -> URL? {
        let value = attribute(node, kAXURLAttribute)
        return (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
    }

    private func state(_ node: AXUIElement, client: MeetingClient, labels titles: [String]? = nil) -> MeetingMicState? {
        let id = attribute(node, kAXIdentifierAttribute) as? String ?? ""
        let states = Set((titles ?? labels(node)).compactMap { client.micState(label: $0, identifier: id) })
        return states.count == 1 ? states.first : nil
    }

    private func labels(_ node: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { attribute(node, $0) as? String }
    }

    nonisolated static func systemAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
