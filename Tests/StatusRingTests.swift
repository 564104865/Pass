import AppKit
import XCTest
@testable import Pass

final class StatusRingTests: XCTestCase {
    func testNativePointSizeAndBitmapScales() throws {
        let image = StatusRing.image(provider: "Demo", used: 25, window: 100, paused: false)
        XCTAssertEqual(image.size, NSSize(width: 20, height: 20))
        XCTAssertFalse(image.isTemplate)
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        XCTAssertEqual(bitmaps.map(\.pixelsWide).sorted(), [20, 40])
        for bitmap in bitmaps {
            XCTAssertEqual(bitmap.size, image.size)
            XCTAssertEqual(bitmap.pixelsHigh, bitmap.pixelsWide)
            XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0)
            XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2,
                                                                y: bitmap.pixelsHigh / 2)).alphaComponent, 0.9)
        }
    }

    func testProgressStartsAtTopAndAdvancesClockwise() throws {
        let bitmap = try render(used: 25, window: 100)
        let upperRight = try color(bitmap, x: 31, y: 8)
        let upperLeft = try color(bitmap, x: 8, y: 8)
        XCTAssertGreaterThan(upperRight.blueComponent - upperRight.redComponent, 0.4)
        XCTAssertLessThan(abs(upperLeft.blueComponent - upperLeft.redComponent), 0.15)
    }

    func testThresholdColorsOnBothSidesOfEachBoundary() throws {
        let normal = try color(render(used: 799, window: 1000), x: 36, y: 20)
        let warning = try color(render(used: 800, window: 1000), x: 36, y: 20)
        let lastWarning = try color(render(used: 949, window: 1000), x: 36, y: 20)
        let critical = try color(render(used: 950, window: 1000), x: 36, y: 20)
        XCTAssertGreaterThan(normal.blueComponent, normal.redComponent)
        XCTAssertGreaterThan(warning.redComponent, warning.greenComponent)
        XCTAssertGreaterThan(warning.greenComponent, warning.blueComponent)
        XCTAssertEqual(warning, lastWarning)
        XCTAssertGreaterThan(critical.redComponent, critical.greenComponent)
        XCTAssertLessThan(critical.greenComponent, warning.greenComponent - 0.2)
    }

    func testNinetyFivePercentLeavesAGap() throws {
        let gap = try color(render(used: 95, window: 100), x: 17, y: 3)
        let full = try color(render(used: 100, window: 100), x: 17, y: 3)
        XCTAssertLessThan(abs(gap.redComponent - gap.greenComponent), 0.15)
        XCTAssertGreaterThan(full.redComponent - full.greenComponent, 0.4)
    }

    func testPauseDescriptionReflectsAutomaticHandoff() {
        let paused = StatusRing.image(provider: "Demo", used: 98, window: 100, paused: true)
        XCTAssertEqual(paused.accessibilityDescription, "Demo，自动交接已暂停")
    }

    func testMissingProviderUsesPassIcon() throws {
        let image = StatusRing.image(provider: nil, used: 0, window: 0, paused: false)
        let bitmap = try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }
            .first { $0.pixelsWide == 40 })
        let generic = try render(used: 0, window: 0)
        XCTAssertNotEqual(try color(bitmap, x: 20, y: 29), try color(generic, x: 20, y: 29))
        XCTAssertEqual(image.accessibilityDescription, "用量不可用")
    }

    func testZeroMissingAndPausedHaveDifferentGeometry() throws {
        let zero = try render(used: 0, window: 100)
        let missing = try render(used: 0, window: 0)
        let paused = try render(used: 95, window: 100, paused: true)
        XCTAssertGreaterThan(try color(zero, x: 36, y: 20).alphaComponent, 0.9)
        XCTAssertEqual(try color(missing, x: 36, y: 20).alphaComponent, 0)
        XCTAssertGreaterThan(try color(paused, x: 36, y: 20).alphaComponent, 0.9)
        let pauseBar = try color(paused, x: 17, y: 35)
        let gap = try color(paused, x: 19, y: 35)
        XCTAssertGreaterThan(pauseBar.redComponent, gap.redComponent + 0.2)
        XCTAssertLessThan(abs(pauseBar.redComponent - pauseBar.blueComponent), 0.15)
    }

    func testCacheUsesRenderedStateAndClampsExtremeInputs() {
        let missing = StatusRing.image(provider: nil, used: 0, window: 0, paused: false)
        XCTAssertTrue(missing === StatusRing.image(provider: "", used: 5, window: Int.min, paused: false))
        XCTAssertTrue(missing === StatusRing.image(provider: nil, used: Int.min, window: 100, paused: false))

        let paused = StatusRing.image(provider: nil, used: 99, window: 100, paused: true)
        XCTAssertTrue(paused === StatusRing.image(provider: nil, used: 0, window: 0, paused: true))
        XCTAssertFalse(paused === missing)

        let full = StatusRing.image(provider: "Demo", used: Int.max, window: Int.max, paused: false)
        XCTAssertTrue(full === StatusRing.image(provider: " Demo ", used: Int.max, window: 100, paused: false))
        XCTAssertFalse(full === StatusRing.image(provider: "Demo", used: Int.max - 1, window: Int.max, paused: false))
        XCTAssertFalse(full === StatusRing.image(provider: "Another Demo", used: 100, window: 100, paused: false))

        let bucket = StatusRing.image(provider: nil, used: 801, window: 1000, paused: false)
        XCTAssertTrue(bucket === StatusRing.image(provider: nil, used: 804, window: 1000, paused: false))
        XCTAssertFalse(bucket === StatusRing.image(provider: nil, used: 805, window: 1000, paused: false))
    }

    private func render(used: Int, window: Int, paused: Bool = false) throws -> NSBitmapImageRep {
        let image = StatusRing.image(provider: "Demo", used: used, window: window, paused: paused)
        return try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }
            .first { $0.pixelsWide == 40 })
    }

    private func color(_ bitmap: NSBitmapImageRep, x: Int, y: Int) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }
}
