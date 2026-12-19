@testable import CUAStreamCore
import XCTest

final class HotkeyKeyTests: XCTestCase {
    func testBuiltinTableMatchesSpec() {
        let t = HotkeyTable.builtin.entries
        XCTAssertEqual(Set(t.keys), ["spotlight", "mission_control", "space_left", "space_right", "app_windows",
                                     "screenshot_full", "screenshot_region", "screenshot_window", "launchpad", "show_desktop"])
        XCTAssertEqual(t["spotlight"]?.steps, [["hotkey", "cmd+space"]])
        XCTAssertEqual(t["mission_control"]?.steps, [["hotkey", "ctrl+up"]])
        XCTAssertEqual(t["space_left"]?.steps, [["hotkey", "ctrl+left"]])
        XCTAssertEqual(t["space_right"]?.steps, [["hotkey", "ctrl+right"]])
        XCTAssertEqual(t["app_windows"]?.steps, [["hotkey", "ctrl+down"]])
        XCTAssertEqual(t["screenshot_full"]?.steps, [["hotkey", "cmd+shift+3"]])
        XCTAssertEqual(t["screenshot_region"]?.steps, [["hotkey", "cmd+shift+4"]])
        XCTAssertEqual(t["screenshot_window"]?.steps, [["hotkey", "cmd+shift+4"], ["key", "space"]])
        XCTAssertEqual(t["launchpad"]?.steps, [["key", "f4"]])
        XCTAssertEqual(t["show_desktop"]?.steps, [["key", "f11"]])
    }

    func testOverrideMergesWithoutCodeChange() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hk-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("hotkeys.json")
        try Data(#"{"Lock_Screen": {"description": "⌃⌘Q", "steps": [["hotkey", "ctrl+cmd+q"]]}, "launchpad": {"description": "F4 alt", "steps": [["key", "f5"]]}}"#.utf8).write(to: f)
        let (t, warn) = HotkeyTable.load(overridePath: f.path)
        XCTAssertNil(warn)
        XCTAssertEqual(t.entries["lock_screen"]?.steps, [["hotkey", "ctrl+cmd+q"]])
        XCTAssertEqual(t.entries["launchpad"]?.steps, [["key", "f5"]])
        XCTAssertEqual(t.entries["spotlight"]?.steps, [["hotkey", "cmd+space"]])
        XCTAssertEqual(try CommandParser.parse(["hotkey", "lock_screen"], hotkeys: t), .hotkey("lock_screen"))
    }

    func testBadOverrideIsReportedAndIgnored() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("hk-bad-\(UUID()).json")
        try Data(#"{"x": {"description": "d", "steps": [[]]}}"#.utf8).write(to: f)
        let (t, warn) = HotkeyTable.load(overridePath: f.path)
        XCTAssertNotNil(warn)
        XCTAssertEqual(t, HotkeyTable.builtin)
        XCTAssertEqual(HotkeyTable.load(overridePath: "/nonexistent/hotkeys.json").0, HotkeyTable.builtin)
    }

    func testKeyCodes() {
        XCTAssertEqual(KeyCodes.code(for: "shift"), 56)
        XCTAssertEqual(KeyCodes.code(for: "cmd"), 55)
        XCTAssertEqual(KeyCodes.code(for: "esc"), 53)
        XCTAssertEqual(KeyCodes.code(for: "a"), 0)
        XCTAssertEqual(KeyCodes.code(for: "return"), 36)
        XCTAssertTrue(KeyCodes.isModifier("alt"))
        XCTAssertFalse(KeyCodes.isModifier("a"))
        XCTAssertEqual(KeyCodes.escKeycode, 53)
        // Every holdable non-mouse alias resolves to a keycode.
        for n in ["shift", "cmd", "alt", "ctrl", "fn", "tab", "space", "arrow-up", "f1", "f16", "z", "9"] {
            XCTAssertNotNil(KeyCodes.code(for: n), n)
        }
    }

    func testTapKeysCoverCliclickList() {
        for n in ["esc", "return", "enter", "tab", "space", "delete", "fwd-delete", "home", "end", "page-up", "page-down",
                  "arrow-up", "arrow-down", "arrow-left", "arrow-right", "f1", "f16", "num-0", "mute"] {
            XCTAssertTrue(KeyNames.tapKeys.contains(n), n)
        }
    }
}
