import AppKit
import Testing

@testable import amanu

@Suite("Dock recording status", .serialized)
@MainActor
struct DockPresentationTests {
    @Test("Recording updates the Dock badge and preserves the tile's icon")
    func recordingKeepsIcon() {
        let window = makeWindow()
        let icon = NSImageView()
        window.dockTile.contentView = icon

        DockPresentation.update(state: .recording, elapsed: "1:23", tile: window.dockTile)

        #expect(window.dockTile.badgeLabel == "1:23")
        #expect(window.dockTile.contentView === icon)
    }

    @Test("Idle clears the Dock badge and preserves the tile's icon")
    func idleKeepsIcon() {
        let window = makeWindow()
        let icon = NSImageView()
        window.dockTile.contentView = icon
        window.dockTile.badgeLabel = "9:59"

        DockPresentation.update(state: .idle, elapsed: nil, tile: window.dockTile)

        #expect(window.dockTile.badgeLabel == nil)
        #expect(window.dockTile.contentView === icon)
    }

    // A window owns a real Dock tile without resolving the test host's default icon.
    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        return NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 64),
                        styleMask: .borderless, backing: .buffered, defer: true)
    }
}
