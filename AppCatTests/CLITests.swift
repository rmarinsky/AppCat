@testable import AppCat
import XCTest

final class CLITests: XCTestCase {
    func testArgumentsSplitOptionsFlagsAndPositionals() {
        let args = CLIArguments(["https://x.com", "--browser", "Chrome", "--private", "--profile=Work"])
        XCTAssertEqual(args.positional, ["https://x.com"])
        XCTAssertEqual(args.options, ["browser": "Chrome", "profile": "Work"])
        XCTAssertEqual(args.flags, ["private"])
    }

    func testOnlyKnownCommandsRunTheCLI() {
        MainActor.assumeIsolated {
            XCTAssertTrue(AppCatCLI.handles(["rules", "list"]))
            XCTAssertFalse(AppCatCLI.handles([]))
            XCTAssertFalse(AppCatCLI.handles(["-NSDocumentRevisionsDebugMode", "YES"]))
        }
    }

    func testPatchParsesJSONValuesNestedKeysAndHotkeyCodes() throws {
        var object: [String: Any] = ["isVisible": true, "profileHotkeys": ["Default": "a"]]
        try CLIPatch.apply(
            ["isVisible=false", "sortOrder=2", "displayName=Work Chrome", "hotkey=g", "profileHotkeys.Profile 1=w"],
            to: &object
        )
        XCTAssertEqual(object["isVisible"] as? Bool, false)
        XCTAssertEqual(object["sortOrder"] as? Int, 2)
        XCTAssertEqual(object["displayName"] as? String, "Work Chrome")
        XCTAssertEqual(object["hotkeyKeyCode"] as? UInt16, KeyCodeMap.keyCode(for: "g"))
        XCTAssertEqual(object["profileHotkeys"] as? [String: String], ["Default": "a", "Profile 1": "w"])
        XCTAssertEqual((object["profileHotkeyKeyCodes"] as? [String: UInt16])?["Profile 1"], KeyCodeMap.keyCode(for: "w"))
        XCTAssertThrowsError(try CLIPatch.apply(["novalue"], to: &object))
    }
}
