import Foundation

/// Held-input bookkeeping persisted as `held.json` in the run directory.
/// Order matters: release-all releases in reverse hold order (last held,
/// first released), mouse buttons before keys so a drag ends before its
/// modifiers lift.
public struct HeldState: Codable, Equatable, Sendable {
    public private(set) var keys: [String] = []
    public private(set) var buttons: [String] = []

    public init(keys: [String] = [], buttons: [String] = []) {
        self.keys = keys
        self.buttons = buttons
    }

    public var isEmpty: Bool { keys.isEmpty && buttons.isEmpty }
    public var all: [String] { buttons + keys }

    /// Record a hold. Returns false if it was already held (idempotent; caller
    /// should not post a second down event).
    @discardableResult
    public mutating func hold(_ name: String) -> Bool {
        if KeyNames.isMouseButton(name) {
            if buttons.contains(name) { return false }
            buttons.append(name)
        } else {
            if keys.contains(name) { return false }
            keys.append(name)
        }
        return true
    }

    /// Record a release. Returns false if it was not held.
    @discardableResult
    public mutating func release(_ name: String) -> Bool {
        if KeyNames.isMouseButton(name) {
            guard let i = buttons.firstIndex(of: name) else { return false }
            buttons.remove(at: i)
        } else {
            guard let i = keys.firstIndex(of: name) else { return false }
            keys.remove(at: i)
        }
        return true
    }

    /// Everything to release, in release order, and clear the state.
    public mutating func releaseAll() -> [String] {
        let order = Array(buttons.reversed()) + Array(keys.reversed())
        keys.removeAll()
        buttons.removeAll()
        return order
    }

    /// CGEventFlags mask for the currently held modifiers.
    public var modifierFlags: UInt64 {
        keys.reduce(0) { $0 | (KeyCodes.modifierFlags[$1] ?? 0) }
    }
}
