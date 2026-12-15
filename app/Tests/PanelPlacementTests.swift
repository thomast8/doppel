import XCTest
@testable import DoppelMenuBar

final class PanelPlacementTests: XCTestCase {
    // A 1440 x 900 screen whose menu bar takes the top 25 pt.
    private let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let size = CGSize(width: 360, height: 400)

    func testPanelHangsBelowTheMenuBarAlignedWithTheIcon() {
        let item = CGRect(x: 1000, y: 875, width: 24, height: 25)
        let origin = PanelPlacement.origin(
            itemFrame: item, fallbackX: 0, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(origin.x, 1000)
        XCTAssertEqual(origin.y, 875 - PanelPlacement.gap - 400)
    }

    func testPanelNearTheRightEdgeStaysOnScreen() {
        let item = CGRect(x: 1400, y: 875, width: 24, height: 25)
        let origin = PanelPlacement.origin(
            itemFrame: item, fallbackX: 0, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(origin.x, 1440 - PanelPlacement.margin - 360)
    }

    /// A menu bar manager such as Thaw can keep the real icon pushed off the
    /// screen while it shows a copy in its own bar. The panel then opens where
    /// the click happened, not at the icon's off-screen position.
    func testIconOffScreenFallsBackToTheClickPosition() {
        let item = CGRect(x: -3000, y: 875, width: 24, height: 25)
        let origin = PanelPlacement.origin(
            itemFrame: item, fallbackX: 700, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(origin.x, 700 - 180)
        XCTAssertEqual(origin.y, 875 - PanelPlacement.gap - 400)
    }

    func testMissingIconFrameFallsBackAndClampsToTheLeftEdge() {
        let origin = PanelPlacement.origin(
            itemFrame: nil, fallbackX: 20, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(origin.x, PanelPlacement.margin)
    }
}
