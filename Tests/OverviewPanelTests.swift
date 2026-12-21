import AppKit
import XCTest
@testable import Pass

final class OverviewPanelTests: XCTestCase {
    @MainActor
    func testPlacementKeepsTopEdgeWhenContentChanges() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = NSRect(x: 708, y: 876, width: 24, height: 24)
        for height: CGFloat in [168, 206, 352] {
            let frame = OverviewPanel.placement(size: NSSize(width: 360, height: height),
                                                anchor: anchor, screen: screen)
            XCTAssertEqual(frame.midX, anchor.midX)
            XCTAssertEqual(frame.maxY, anchor.minY - 3)
        }
    }

    @MainActor
    func testPlacementStaysOnMenuScreenAtEitherEdge() {
        let screen = NSRect(x: -1440, y: 120, width: 1440, height: 900)
        for x: CGFloat in [screen.minX, screen.maxX - 24] {
            let anchor = NSRect(x: x, y: 990, width: 24, height: 30)
            let frame = OverviewPanel.placement(size: NSSize(width: 360, height: 352),
                                                anchor: anchor, screen: screen)
            XCTAssertTrue(screen.insetBy(dx: 6, dy: 0).contains(frame))
            XCTAssertEqual(frame.maxY, 987)
        }
    }
}
