import Foundation

/// Symbolic hotkey table (SPEC §4). Data, not code: the built-in table is a
/// JSON document, and `~/Library/Application Support/cuastream/hotkeys.json`
/// (same shape) is merged over it — add or override entries without a rebuild.
///
/// Each entry is a list of steps; each step is a `cua` argv (without the
/// leading `cua`). Steps run in order with `pause_ms` between them.
public struct HotkeySpec: Codable, Equatable, Sendable {
    public var description: String
    public var steps: [[String]]
    public var pause_ms: Int?
}

public struct HotkeyTable: Equatable, Sendable {
    public var entries: [String: HotkeySpec]

    public static let builtinJSON = """
    {
      "spotlight":         {"description": "⌘Space",            "steps": [["hotkey", "cmd+space"]]},
      "mission_control":   {"description": "⌃↑",                "steps": [["hotkey", "ctrl+up"]]},
      "space_left":        {"description": "⌃←",                "steps": [["hotkey", "ctrl+left"]]},
      "space_right":       {"description": "⌃→",                "steps": [["hotkey", "ctrl+right"]]},
      "app_windows":       {"description": "⌃↓",                "steps": [["hotkey", "ctrl+down"]]},
      "screenshot_full":   {"description": "⌘⇧3",               "steps": [["hotkey", "cmd+shift+3"]]},
      "screenshot_region": {"description": "⌘⇧4",               "steps": [["hotkey", "cmd+shift+4"]]},
      "screenshot_window": {"description": "⌘⇧4 then Space",    "steps": [["hotkey", "cmd+shift+4"], ["key", "space"]], "pause_ms": 250},
      "launchpad":         {"description": "F4",                "steps": [["key", "f4"]]},
      "show_desktop":      {"description": "F11",               "steps": [["key", "f11"]]}
    }
    """

    public static let builtin: HotkeyTable = {
        // Force-try is safe: builtinJSON is a compile-time constant covered by tests.
        try! HotkeyTable.decode(Data(builtinJSON.utf8))
    }()

    public static func decode(_ data: Data) throws -> HotkeyTable {
        let raw = try JSONDecoder().decode([String: HotkeySpec].self, from: data)
        var e: [String: HotkeySpec] = [:]
        for (k, v) in raw {
            guard !v.steps.isEmpty, v.steps.allSatisfy({ !$0.isEmpty }) else {
                throw ParseError("hotkey '\(k)' has an empty step")
            }
            e[k.lowercased()] = v
        }
        return HotkeyTable(entries: e)
    }

    /// Built-in table merged with an override file (override wins per key).
    public static func load(overridePath: String?) -> (HotkeyTable, String?) {
        var t = builtin
        guard let p = overridePath, FileManager.default.fileExists(atPath: p) else { return (t, nil) }
        do {
            let o = try decode(Data(contentsOf: URL(fileURLWithPath: p)))
            for (k, v) in o.entries { t.entries[k] = v }
            return (t, nil)
        } catch {
            return (t, "hotkey override \(p) ignored: \(error)")
        }
    }
}
