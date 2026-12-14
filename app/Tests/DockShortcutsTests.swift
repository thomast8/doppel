import Foundation
import XCTest
@testable import DoppelMenuBar

final class DockShortcutsTests: XCTestCase {
    func testKeepsExistingPinsAndAddsOnlyTheNamedApp() throws {
        let existing: [[String: Any]] = [["tile-data": ["file-label": "Safari"], "GUID": 446]]
        let personal = URL(fileURLWithPath: "/Temporary/Claude Personal.app", isDirectory: true)
        let work = URL(fileURLWithPath: "/Temporary/Claude Veridue.app", isDirectory: true)
        let bundleID = "com.anthropic.claudefordesktop.doppel-personal"
        let updated = try XCTUnwrap(DockShortcuts.adding(personal, name: "Claude Personal",
                                                         bundleID: bundleID, to: existing))
        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(NSDictionary(dictionary: updated[0]), NSDictionary(dictionary: existing[0]))
        let data = try XCTUnwrap(updated[1]["tile-data"] as? [String: Any])
        XCTAssertEqual(data["file-label"] as? String, "Claude Personal")
        XCTAssertEqual(data["bundle-identifier"] as? String, bundleID)
        XCTAssertEqual((data["file-data"] as? [String: Any])?["_CFURLString"] as? String,
                       "file:///Temporary/Claude%20Personal.app/")
        XCTAssertNil(DockShortcuts.adding(personal, name: "Other label", bundleID: bundleID, to: updated))
        XCTAssertEqual(DockShortcuts.adding(work, name: "Claude Veridue",
                                            bundleID: "com.anthropic.claudefordesktop.doppel-veridue",
                                            to: updated)?.count, 3)
    }
}
