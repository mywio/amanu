import AppKit
import Testing
@testable import amanu

struct DictationIndicatorGeometryTests {
    @Test("Every preset stays inside a monitor with a negative desktop origin")
    func presetsFitOtherDisplays() {
        let visible = CGRect(x: -1_920, y: 120, width: 1_920, height: 1_040)
        let available = visible.insetBy(dx: 24, dy: 24)
        for placement in DictationIndicatorPlacement.allCases {
            let frame = DictationIndicatorGeometry.frame(
                size: CGSize(width: 370, height: 62), visibleFrame: visible,
                placement: placement, position: .init(), margin: 24)
            #expect(available.contains(frame))
            #expect(frame.width == 370 && frame.height == 62)
        }
        let topLeft = DictationIndicatorGeometry.frame(
            size: CGSize(width: 370, height: 62), visibleFrame: visible,
            placement: .topLeft, position: .init(), margin: 24)
        #expect(topLeft.minX == available.minX)
        #expect(topLeft.maxY == available.maxY)
        let bottomRight = DictationIndicatorGeometry.frame(
            size: CGSize(width: 370, height: 62), visibleFrame: visible,
            placement: .bottomRight, position: .init(), margin: 24)
        #expect(bottomRight.maxX == available.maxX)
        #expect(bottomRight.minY == available.minY)
    }

    @Test("Dragging a custom position round-trips across monitor origins")
    func customPositionRoundTrip() {
        let visible = CGRect(x: -1_600, y: -900, width: 1_600, height: 900)
        let position = DictationIndicatorPosition(displayID: 7, x: 0.23, y: 0.79)
        let frame = DictationIndicatorGeometry.frame(
            size: CGSize(width: 555, height: 93), visibleFrame: visible,
            placement: .custom, position: position, margin: 32)
        let recovered = DictationIndicatorGeometry.position(
            frame: frame, visibleFrame: visible, displayID: 7, margin: 32)
        #expect(recovered.displayID == 7)
        #expect(abs(recovered.x - position.x) < 0.000_001)
        #expect(abs(recovered.y - position.y) < 0.000_001)
    }

    @Test("A scaled indicator and excessive margin remain reachable on a small display")
    func oversizeIndicatorIsClamped() {
        let visible = CGRect(x: 200, y: 300, width: 240, height: 120)
        let frame = DictationIndicatorGeometry.frame(
            size: CGSize(width: 740, height: 124), visibleFrame: visible,
            placement: .bottomRight, position: .init(), margin: 200)
        #expect(visible.contains(frame))
        #expect(frame.width > 0 && frame.height > 0)
        let saved = DictationIndicatorGeometry.position(
            frame: frame, visibleFrame: visible, displayID: nil, margin: 200)
        #expect(saved.x.isFinite && saved.y.isFinite)
        #expect((0...1).contains(saved.x) && (0...1).contains(saved.y))
    }

    @Test("A drag outside visible bounds snaps back to a reachable custom position")
    func dragOutsideDisplay() {
        let visible = CGRect(x: 0, y: 0, width: 1_000, height: 700)
        let position = DictationIndicatorGeometry.position(
            frame: CGRect(x: -800, y: 900, width: 370, height: 62),
            visibleFrame: visible, displayID: 4, margin: 24)
        #expect(position.x == 0 && position.y == 1)
        let corrected = DictationIndicatorGeometry.frame(
            size: CGSize(width: 370, height: 62), visibleFrame: visible,
            placement: .custom, position: position, margin: 24)
        #expect(visible.insetBy(dx: 24, dy: 24).contains(corrected))
    }
}
