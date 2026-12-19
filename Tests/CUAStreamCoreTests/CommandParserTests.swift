@testable import CUAStreamCore
import XCTest

final class CommandParserTests: XCTestCase {
    func p(_ s: String...) throws -> AdapterCommand { try CommandParser.parse(s) }
    func bad(_ s: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CommandParser.parse(s), "expected parse error for \(s)", file: file, line: line)
    }

    // move
    func testMove() throws {
        XCTAssertEqual(try p("move", "10,20"), .move(Point(10, 20), .fastest))
        XCTAssertEqual(try p("move", "10,20", "balanced"), .move(Point(10, 20), .balanced))
        XCTAssertEqual(try p("move", "10.5,-20", "DELIBERATE"), .move(Point(10.5, -20), .deliberate))
        XCTAssertEqual(try p("MOVE", "0,0", "fastest"), .move(Point(0, 0), .fastest))
    }
    func testMoveMalformed() {
        bad(["move"]); bad(["move", "10"]); bad(["move", "10,20,30"]); bad(["move", "a,b"])
        bad(["move", "10,20", "warp"]); bad(["move", "10,20", "fast", "x"]); bad(["move", ",20"])
        bad(["move", "nan,1"]); bad(["move", "inf,1"])
    }

    // click
    func testClick() throws {
        XCTAssertEqual(try p("click"), .click(nil, .left, global: false))
        XCTAssertEqual(try p("click", "5,6"), .click(Point(5, 6), .left, global: false))
        XCTAssertEqual(try p("click", "5,6", "right"), .click(Point(5, 6), .right, global: false))
        XCTAssertEqual(try p("click", "middle"), .click(nil, .middle, global: false))
        XCTAssertEqual(try p("click", "5,6", "left", "--global"), .click(Point(5, 6), .left, global: true))
        XCTAssertEqual(try p("click", "--global"), .click(nil, .left, global: true))
    }
    func testClickMalformed() {
        bad(["click", "5,6", "7,8"]); bad(["click", "upper"]); bad(["click", "5"]); bad(["click", "5,6", "left", "x"])
        bad(["click", "middle", "--global"])
    }

    func testDblclickDrag() throws {
        XCTAssertEqual(try p("dblclick", "1,2"), .dblclick(Point(1, 2)))
        XCTAssertEqual(try p("drag", "1,2", "3,4"), .drag(Point(1, 2), Point(3, 4)))
        bad(["dblclick"]); bad(["dblclick", "1,2", "3,4"]); bad(["drag", "1,2"]); bad(["drag", "1,2", "3"])
    }

    // scroll
    func testScroll() throws {
        XCTAssertEqual(try p("scroll", "5"), .scroll(dy: 5, dx: 0, at: nil))
        XCTAssertEqual(try p("scroll", "-3,2"), .scroll(dy: -3, dx: 2, at: nil))
        XCTAssertEqual(try p("scroll", "0,-4", "100,200"), .scroll(dy: 0, dx: -4, at: Point(100, 200)))
    }
    func testScrollMalformed() {
        bad(["scroll"]); bad(["scroll", "0"]); bad(["scroll", "0,0"]); bad(["scroll", "x"]); bad(["scroll", "1,2,3"])
        bad(["scroll", "1", "2"]); bad(["scroll", "1.5"])
    }
    func testScrollSteps() {
        XCTAssertTrue(CommandParser.scrollSteps(dy: 5, dx: 0).elementsEqual([("down", 5)], by: ==))
        XCTAssertTrue(CommandParser.scrollSteps(dy: -3, dx: 2).elementsEqual([("up", 3), ("right", 2)], by: ==))
        XCTAssertTrue(CommandParser.scrollSteps(dy: 0, dx: -4).elementsEqual([("left", 4)], by: ==))
    }

    // keys
    func testKey() throws {
        XCTAssertEqual(try p("key", "return"), .key("return"))
        XCTAssertEqual(try p("key", "Escape"), .key("esc"))
        XCTAssertEqual(try p("key", "up"), .key("arrow-up"))
        XCTAssertEqual(try p("key", "PageDown"), .key("page-down"))
        XCTAssertEqual(try p("key", "f12"), .key("f12"))
        XCTAssertEqual(try p("key", "a"), .key("a"))
        bad(["key"]); bad(["key", "hyperdrive"]); bad(["key", "a", "b"]); bad(["key", "f17"])
    }
    func testHoldRelease() throws {
        XCTAssertEqual(try p("key_hold", "shift"), .keyHold("shift"))
        XCTAssertEqual(try p("key_hold", "Command"), .keyHold("cmd"))
        XCTAssertEqual(try p("key_hold", "option"), .keyHold("alt"))
        XCTAssertEqual(try p("key_release", "ctrl"), .keyRelease("ctrl"))
        XCTAssertEqual(try p("key_hold", "a"), .keyHold("a"))
        XCTAssertEqual(try p("key_hold", "mouse_left"), .keyHold("mouse_left"))
        XCTAssertEqual(try p("key_release", "mouse-right"), .keyRelease("mouse_right"))
        XCTAssertEqual(try p("release_all"), .releaseAll)
        bad(["key_hold"]); bad(["key_hold", "mouse_up"]); bad(["key_hold", "volume-up"]); bad(["release_all", "x"])
        bad(["key_release", "shift", "cmd"])
    }

    // text
    func testText() throws {
        XCTAssertEqual(try p("text", "hello", "world"), .text("hello world"))
        XCTAssertEqual(try p("text", "--", "--not-a-flag"), .text("--not-a-flag"))
        XCTAssertEqual(try CommandParser.parse(["text   spaced  out "]), .text("  spaced  out "))
        XCTAssertEqual(try p("text", "Ünïcødé ✓"), .text("Ünïcødé ✓"))
        bad(["text"]); bad(["text", "--"])
    }

    // hotkey
    func testHotkey() throws {
        for k in ["spotlight", "mission_control", "space_left", "space_right", "app_windows",
                  "screenshot_full", "screenshot_region", "screenshot_window", "launchpad", "show_desktop"] {
            XCTAssertEqual(try p("hotkey", k), .hotkey(k))
        }
        XCTAssertEqual(try p("hotkey", "Spotlight"), .hotkey("spotlight"))
        bad(["hotkey"]); bad(["hotkey", "self_destruct"]); bad(["hotkey", "spotlight", "x"])
    }

    // sleep / wait / inspect / hangup
    func testMisc() throws {
        XCTAssertEqual(try p("sleep", "250"), .sleep(ms: 250))
        XCTAssertEqual(try p("sleep", "0"), .sleep(ms: 0))
        XCTAssertEqual(try p("wait_settled"), .waitSettled(ms: 1500))
        XCTAssertEqual(try p("wait_settled", "800"), .waitSettled(ms: 800))
        XCTAssertEqual(try p("inspect"), .inspect)
        XCTAssertEqual(try p("hangup"), .hangup)
        bad(["sleep"]); bad(["sleep", "-1"]); bad(["sleep", "abc"]); bad(["sleep", "600001"])
        bad(["wait_settled", "0"]); bad(["wait_settled", "x"]); bad(["wait_settled", "1", "2"])
        bad(["inspect", "x"]); bad(["hangup", "now"])
    }

    func testUnknownAndEmpty() {
        bad([]); bad([""]); bad(["teleport", "1,2"]); bad(["label", "1,2", ":", "x"])
    }

    func testSingleStringForm() throws {
        XCTAssertEqual(try CommandParser.parse(["click 10,20 right"]), .click(Point(10, 20), .right, global: false))
        XCTAssertEqual(try CommandParser.parse(["move 1,2 balanced"]), .move(Point(1, 2), .balanced))
        XCTAssertEqual(try CommandParser.parse(["text hello there"]), .text("hello there"))
    }

    func testEveryVerbParses() {
        // Each §4 row has at least one accepted form.
        let samples: [[String]] = [["move", "1,1"], ["click"], ["dblclick", "1,1"], ["drag", "1,1", "2,2"], ["scroll", "1"],
                                   ["key", "tab"], ["key_hold", "shift"], ["key_release", "shift"], ["release_all"],
                                   ["text", "x"], ["hotkey", "spotlight"], ["sleep", "1"], ["wait_settled"], ["inspect"], ["hangup"]]
        XCTAssertEqual(Set(samples.map { $0[0] }), Set(CommandParser.verbs))
        for s in samples { XCTAssertNoThrow(try CommandParser.parse(s), "\(s)") }
    }

    func testPostsInput() throws {
        XCTAssertTrue(try p("click").postsInput)
        XCTAssertTrue(try p("key_hold", "shift").postsInput)
        XCTAssertFalse(try p("sleep", "1").postsInput)
        XCTAssertFalse(try p("wait_settled").postsInput)
        XCTAssertFalse(try p("inspect").postsInput)
    }

    func testGlide() {
        let g = CommandParser.glide(from: Point(0, 0), to: Point(100, 40), steps: 4)
        XCTAssertEqual(g.count, 4)
        XCTAssertEqual(g.last, Point(100, 40))
        XCTAssertEqual(g.first, Point(25, 10))
        XCTAssertEqual(CommandParser.glide(from: Point(5, 5), to: Point(9, 9), steps: 1), [Point(9, 9)])
        XCTAssertEqual(CommandParser.glide(from: Point(0, 0), to: Point(10, 0), steps: 10).count, 10)
        XCTAssertEqual(MoveSpeed.balanced.steps, 4)
        XCTAssertEqual(MoveSpeed.deliberate.steps, 10)
        XCTAssertEqual(MoveSpeed.fastest.steps, 1)
    }
}
