import Foundation

/// Key naming for `key`, `key_hold`, `key_release`.
///
/// `key NAME` goes through `cua key` (cliclick kp: names) — or, for a single
/// printable character, `cua type -- <char>`.
/// `key_hold`/`key_release` are posted by the adapter itself as CGEvents
/// carrying the attribution marker, so they need a virtual keycode.
public enum KeyNames {
    /// Names `cua key` accepts (cliclick kp: list) — canonical spelling.
    public static let tapKeys: Set<String> = {
        var s: Set<String> = [
            "arrow-down", "arrow-left", "arrow-right", "arrow-up", "brightness-down", "brightness-up",
            "delete", "end", "enter", "esc", "fwd-delete", "home", "keys-light-down", "keys-light-toggle",
            "keys-light-up", "mute", "num-clear", "num-divide", "num-enter", "num-equals", "num-minus",
            "num-multiply", "num-plus", "page-down", "page-up", "play-next", "play-pause", "play-previous",
            "return", "space", "tab", "volume-down", "volume-up",
        ]
        for i in 0...9 { s.insert("num-\(i)") }
        for i in 1...16 { s.insert("f\(i)") }
        return s
    }()

    /// Model-friendly aliases → canonical names.
    public static let aliases: [String: String] = [
        "escape": "esc", "up": "arrow-up", "down": "arrow-down", "left": "arrow-left", "right": "arrow-right",
        "arrowup": "arrow-up", "arrowdown": "arrow-down", "arrowleft": "arrow-left", "arrowright": "arrow-right",
        "pageup": "page-up", "pagedown": "page-down", "backspace": "delete", "forwarddelete": "fwd-delete",
        "fwddelete": "fwd-delete", "del": "fwd-delete", "ret": "return",
        "command": "cmd", "option": "alt", "control": "ctrl", "opt": "alt",
        "lshift": "shift", "lcmd": "cmd", "lalt": "alt", "lctrl": "ctrl",
    ]

    public static func canonical(_ raw: String) -> String {
        let l = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        return aliases[l] ?? aliases[l.replacingOccurrences(of: "-", with: "")] ?? l
    }

    /// Validate a `key NAME` argument. Single printable characters are allowed
    /// (typed via `cua type`); otherwise must be a cliclick kp: name.
    public static func normalizeTapKey(_ raw: String) throws -> String {
        if raw.count == 1, let c = raw.unicodeScalars.first, !CharacterSet.controlCharacters.contains(c) {
            return raw
        }
        let c = canonical(raw)
        guard tapKeys.contains(c) else { throw ParseError("key: unknown key '\(raw)'") }
        return c
    }

    /// Validate a `key_hold`/`key_release` argument: a modifier, a mouse button
    /// (mouse_left/right/middle), or any key with a virtual keycode.
    public static func normalizeHoldable(_ raw: String) throws -> String {
        let l = raw.lowercased()
        if l.hasPrefix("mouse") {
            let b = l.replacingOccurrences(of: "-", with: "_")
            guard ["mouse_left", "mouse_right", "mouse_middle"].contains(b) else {
                throw ParseError("unknown mouse button '\(raw)' (mouse_left|mouse_right|mouse_middle)")
            }
            return b
        }
        let c = raw.count == 1 ? l : canonical(raw)
        guard KeyCodes.code(for: c) != nil else { throw ParseError("cannot hold unknown key '\(raw)'") }
        return c
    }

    public static func isMouseButton(_ name: String) -> Bool { name.hasPrefix("mouse_") }
}

/// macOS virtual keycodes (ANSI layout) for the keys the adapter posts itself.
public enum KeyCodes {
    public static let modifiers: [String: UInt16] = [
        "shift": 56, "rshift": 60, "cmd": 55, "rcmd": 54, "alt": 58, "ralt": 61,
        "ctrl": 59, "rctrl": 62, "fn": 63, "capslock": 57,
    ]

    /// CGEventFlags raw masks per modifier name.
    public static let modifierFlags: [String: UInt64] = [
        "shift": 0x0002_0000, "rshift": 0x0002_0000,
        "ctrl": 0x0004_0000, "rctrl": 0x0004_0000,
        "alt": 0x0008_0000, "ralt": 0x0008_0000,
        "cmd": 0x0010_0000, "rcmd": 0x0010_0000,
        "fn": 0x0080_0000, "capslock": 0x0001_0000,
    ]

    public static let keys: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
        "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
        ".": 47, "`": 50,
        "return": 36, "enter": 76, "tab": 48, "space": 49, "delete": 51, "esc": 53, "fwd-delete": 117,
        "home": 115, "end": 119, "page-up": 116, "page-down": 121,
        "arrow-left": 123, "arrow-right": 124, "arrow-down": 125, "arrow-up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
        "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106,
    ]

    public static let escKeycode: Int64 = 53

    public static func code(for name: String) -> UInt16? { modifiers[name] ?? keys[name] }
    public static func isModifier(_ name: String) -> Bool { modifiers[name] != nil }
}
