@testable import AppCat
import AppKit
import XCTest

final class PickerPerformanceTests: XCTestCase {
    /// The scan reads bundles on every core; the list must still come out in one fixed order.
    func testParallelAppScanIsOrderedAndUnique() {
        let first = AppDetector().detectAllApps()
        let second = AppDetector().detectAllApps()

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(first.map(\.sortOrder), Array(first.indices))
        XCTAssertEqual(Set(first.map(\.id)).count, first.count)
    }

    /// A tile that looks the same is skipped on a focus step; one that changed must redraw.
    func testCellEqualityFollowsWhatTheTileShows() {
        func app(icon: NSImage?) -> InstalledApp {
            InstalledApp(
                id: "com.example.app", displayName: "Example", appURL: URL(fileURLWithPath: "/Applications/Example.app"),
                urlSchemes: [], hostPatterns: [], isVisible: true, sortOrder: 0, isSystemApp: false, icon: icon
            )
        }
        let icon = NSImage(size: NSSize(width: 1, height: 1))
        let cell = AppCell(app: app(icon: icon), isFocused: false)

        XCTAssertEqual(cell, AppCell(app: app(icon: icon), isFocused: false))
        XCTAssertNotEqual(cell, AppCell(app: app(icon: icon), isFocused: true))
        XCTAssertNotEqual(cell, AppCell(app: app(icon: NSImage(size: NSSize(width: 1, height: 1))), isFocused: false))
        XCTAssertNotEqual(cell, AppCell(app: app(icon: icon), title: "Other", isFocused: false))
    }
}
