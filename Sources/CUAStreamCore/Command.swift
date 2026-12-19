import Foundation

/// A point in global screen POINTS (cua convention).
public struct Point: Equatable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

public enum MoveSpeed: String, Equatable, Sendable, CaseIterable {
    case fastest, balanced, deliberate
    /// Number of glide steps (each one `cua move`).
    public var steps: Int {
        switch self {
        case .fastest: return 1
        case .balanced: return 4
        case .deliberate: return 10
        }
    }
}

public enum MouseButton: String, Equatable, Sendable, CaseIterable {
    case left, right, middle
}

/// One model-facing command (SPEC §4). One per `cuastream do` call.
public enum AdapterCommand: Equatable, Sendable {
    case move(Point, MoveSpeed)
    case click(Point?, MouseButton, global: Bool)
    case dblclick(Point)
    case drag(Point, Point)
    /// dy > 0 = down, dx > 0 = right. Magnitude = abs value.
    case scroll(dy: Int, dx: Int, at: Point?)
    case key(String)
    case keyHold(String)
    case keyRelease(String)
    case releaseAll
    case text(String)
    case hotkey(String)
    case sleep(ms: Int)
    case waitSettled(ms: Int)
    case inspect
    case hangup

    public var verb: String {
        switch self {
        case .move: return "move"
        case .click: return "click"
        case .dblclick: return "dblclick"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .key: return "key"
        case .keyHold: return "key_hold"
        case .keyRelease: return "key_release"
        case .releaseAll: return "release_all"
        case .text: return "text"
        case .hotkey: return "hotkey"
        case .sleep: return "sleep"
        case .waitSettled: return "wait_settled"
        case .inspect: return "inspect"
        case .hangup: return "hangup"
        }
    }

    /// Commands that post input (and therefore need an intent window).
    public var postsInput: Bool {
        switch self {
        case .sleep, .waitSettled, .inspect, .hangup: return false
        default: return true
        }
    }
}

public struct ParseError: Error, Equatable, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var description: String { message }
}

public enum CommandParser {
    public static let defaultWaitSettledMs = 1500
    public static let maxSleepMs = 600_000

    public static let verbs: [String] = [
        "move", "click", "dblclick", "drag", "scroll", "key", "key_hold", "key_release",
        "release_all", "text", "hotkey", "sleep", "wait_settled", "inspect", "hangup",
    ]

    /// Parse argv tokens after `cuastream do`. Accepts either separate tokens
    /// (`do click 10,20 left`) or one quoted string (`do "click 10,20 left"`).
    public static func parse(_ argv: [String], hotkeys: HotkeyTable = .builtin) throws -> AdapterCommand {
        var tokens = argv
        if tokens.count == 1, tokens[0].contains(" ") {
            let one = String(tokens[0].drop(while: { $0 == " " || $0 == "\t" }))
            if let sp = one.firstIndex(of: " ") {
                let verb = String(one[..<sp])
                let rest = String(one[one.index(after: sp)...])
                if verb.lowercased() == "text" {
                    tokens = [verb, rest]
                } else {
                    tokens = one.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                }
            }
        }
        guard let first = tokens.first, !first.isEmpty else { throw ParseError("empty command") }
        let verb = first.lowercased()
        var args = Array(tokens.dropFirst())

        switch verb {
        case "move":
            guard args.count == 1 || args.count == 2 else { throw ParseError("usage: move X,Y [fastest|balanced|deliberate]") }
            let p = try point(args[0])
            var speed = MoveSpeed.fastest
            if args.count == 2 {
                guard let s = MoveSpeed(rawValue: args[1].lowercased()) else {
                    throw ParseError("move: unknown speed '\(args[1])' (fastest|balanced|deliberate)")
                }
                speed = s
            }
            return .move(p, speed)

        case "click":
            var global = false
            args.removeAll { a in
                if a == "--global" { global = true; return true }
                return false
            }
            var p: Point? = nil
            var button = MouseButton.left
            for a in args {
                if let b = MouseButton(rawValue: a.lowercased()) {
                    button = b
                } else if a.contains(",") {
                    guard p == nil else { throw ParseError("click: more than one point") }
                    p = try point(a)
                } else {
                    throw ParseError("click: unexpected argument '\(a)'")
                }
            }
            if args.count > 2 { throw ParseError("usage: click [X,Y] [left|right|middle] [--global]") }
            if global && button == .middle { throw ParseError("click: --global is not supported for middle") }
            return .click(p, button, global: global)

        case "dblclick":
            guard args.count == 1 else { throw ParseError("usage: dblclick X,Y") }
            return .dblclick(try point(args[0]))

        case "drag":
            guard args.count == 2 else { throw ParseError("usage: drag X1,Y1 X2,Y2") }
            return .drag(try point(args[0]), try point(args[1]))

        case "scroll":
            guard args.count == 1 || args.count == 2 else { throw ParseError("usage: scroll DY[,DX] [X,Y]") }
            let parts = args[0].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 1 || parts.count == 2 else { throw ParseError("scroll: bad delta '\(args[0])'") }
            guard let dy = Int(parts[0].trimmingCharacters(in: .whitespaces)) else { throw ParseError("scroll: bad DY '\(parts[0])'") }
            var dx = 0
            if parts.count == 2 {
                guard let v = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { throw ParseError("scroll: bad DX '\(parts[1])'") }
                dx = v
            }
            if dy == 0 && dx == 0 { throw ParseError("scroll: DY and DX are both 0") }
            let at = args.count == 2 ? try point(args[1]) : nil
            return .scroll(dy: dy, dx: dx, at: at)

        case "key":
            guard args.count == 1 else { throw ParseError("usage: key NAME") }
            return .key(try KeyNames.normalizeTapKey(args[0]))

        case "key_hold", "key_release":
            guard args.count == 1 else { throw ParseError("usage: \(verb) NAME") }
            let name = try KeyNames.normalizeHoldable(args[0])
            return verb == "key_hold" ? .keyHold(name) : .keyRelease(name)

        case "release_all":
            guard args.isEmpty else { throw ParseError("usage: release_all") }
            return .releaseAll

        case "text":
            guard !args.isEmpty else { throw ParseError("usage: text <string>") }
            var a = args
            if a.first == "--" { a.removeFirst() }
            let s = a.joined(separator: " ")
            guard !s.isEmpty else { throw ParseError("text: empty string") }
            return .text(s)

        case "hotkey":
            guard args.count == 1 else { throw ParseError("usage: hotkey <symbolic>") }
            let name = args[0].lowercased()
            guard hotkeys.entries[name] != nil else {
                throw ParseError("hotkey: unknown '\(args[0])' (known: \(hotkeys.entries.keys.sorted().joined(separator: ", ")))")
            }
            return .hotkey(name)

        case "sleep":
            guard args.count == 1, let ms = Int(args[0]), ms >= 0, ms <= maxSleepMs else {
                throw ParseError("usage: sleep MS (0...\(maxSleepMs))")
            }
            return .sleep(ms: ms)

        case "wait_settled":
            guard args.count <= 1 else { throw ParseError("usage: wait_settled [MS]") }
            if args.isEmpty { return .waitSettled(ms: defaultWaitSettledMs) }
            guard let ms = Int(args[0]), ms > 0, ms <= maxSleepMs else { throw ParseError("wait_settled: bad MS '\(args[0])'") }
            return .waitSettled(ms: ms)

        case "inspect":
            guard args.isEmpty else { throw ParseError("usage: inspect") }
            return .inspect

        case "hangup":
            guard args.isEmpty else { throw ParseError("usage: hangup") }
            return .hangup

        default:
            throw ParseError("unknown command '\(first)' (known: \(verbs.joined(separator: ", ")))")
        }
    }

    /// Parse "X,Y" (integers or decimals, negatives allowed for multi-display).
    public static func point(_ s: String) throws -> Point {
        let parts = s.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite else {
            throw ParseError("bad point '\(s)' (expected X,Y)")
        }
        return Point(x, y)
    }

    /// Glide waypoints from `from` to `to` in `steps` equal increments (last == to).
    public static func glide(from: Point, to: Point, steps: Int) -> [Point] {
        let n = max(1, steps)
        return (1...n).map { i in
            let t = Double(i) / Double(n)
            return Point((from.x + (to.x - from.x) * t).rounded(), (from.y + (to.y - from.y) * t).rounded())
        }
    }

    /// cua scroll invocations for a delta: [(direction, amount)]. Vertical first.
    public static func scrollSteps(dy: Int, dx: Int) -> [(String, Int)] {
        var out: [(String, Int)] = []
        if dy != 0 { out.append((dy > 0 ? "down" : "up", abs(dy))) }
        if dx != 0 { out.append((dx > 0 ? "right" : "left", abs(dx))) }
        return out
    }
}
