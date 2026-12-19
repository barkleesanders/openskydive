import CoreGraphics
import Foundation

/// Posts marked CGEvents (userData = Attribution.marker) for the inputs the
/// adapter owns directly: held keys/modifiers, held mouse buttons, middle click.
/// Shared by the CLI (`key_hold`, `key_release`, `release_all`) and the
/// daemon (force-release on STOP/TAKEOVER).
public enum MarkedPoster {
    static func source(_ userData: Int64) -> CGEventSource? {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.userData = userData
        return s
    }

    public static func cursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// Press (down=true) or lift a key or modifier. `heldFlags` = the modifier
    /// mask that should be in effect AFTER this event.
    public static func key(_ name: String, down: Bool, heldFlags: UInt64, userData: Int64 = Attribution.marker) -> Bool {
        guard let code = KeyCodes.code(for: name), let src = source(userData),
              let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { return false }
        if KeyCodes.isModifier(name) { e.type = .flagsChanged }
        e.flags = CGEventFlags(rawValue: heldFlags)
        e.post(tap: .cghidEventTap)
        return true
    }

    public static func button(_ name: String, down: Bool, at: CGPoint? = nil, userData: Int64 = Attribution.marker) -> Bool {
        let p = at ?? cursor()
        let (type, btn): (CGEventType, CGMouseButton)
        switch name {
        case "mouse_left": (type, btn) = (down ? .leftMouseDown : .leftMouseUp, .left)
        case "mouse_right": (type, btn) = (down ? .rightMouseDown : .rightMouseUp, .right)
        case "mouse_middle": (type, btn) = (down ? .otherMouseDown : .otherMouseUp, .center)
        default: return false
        }
        guard let src = source(userData), let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: btn) else { return false }
        e.post(tap: .cghidEventTap)
        return true
    }

    /// Release everything in `held` (in release order); returns names released.
    @discardableResult
    public static func releaseAll(_ held: inout HeldState) -> [String] {
        var remainingFlags = held.modifierFlags
        let order = held.releaseAll()
        var done: [String] = []
        for n in order {
            if KeyNames.isMouseButton(n) {
                if button(n, down: false) { done.append(n) }
            } else {
                remainingFlags &= ~(KeyCodes.modifierFlags[n] ?? 0)
                if key(n, down: false, heldFlags: remainingFlags) { done.append(n) }
            }
        }
        return done
    }
}
