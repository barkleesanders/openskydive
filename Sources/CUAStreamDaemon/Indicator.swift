import AppKit

/// `● CUASTREAM LIVE — Esc×2 to stop`: borderless, non-activating, click-through
/// NSPanel pinned top-right of the captured display. Never takes focus.
final class Indicator {
    private var panel: NSPanel?

    func show(onDisplayFrame cgFrame: CGRect?) {
        let text = "● CUASTREAM LIVE — Esc×2 to stop"
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        let size = (text as NSString).size(withAttributes: [.font: font])
        let w = ceil(size.width) + 24, h = ceil(size.height) + 12

        // Resolve the NSScreen for the captured display (CG coords are top-left origin).
        var screen = NSScreen.main ?? NSScreen.screens.first
        if let f = cgFrame {
            for s in NSScreen.screens {
                if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   CGDisplayBounds(CGDirectDisplayID(n.uint32Value)).intersects(f) {
                    screen = s
                    break
                }
            }
        }
        guard let sc = screen else { return }
        let vf = sc.frame
        let rect = NSRect(x: vf.maxX - w - 12, y: vf.maxY - h - 34, width: w, height: h)

        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true

        let v = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(calibratedRed: 0.80, green: 0.08, blue: 0.10, alpha: 0.92).cgColor
        v.layer?.cornerRadius = h / 2
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = .white
        label.frame = NSRect(x: 12, y: (h - ceil(size.height)) / 2, width: ceil(size.width) + 2, height: ceil(size.height))
        v.addSubview(label)
        p.contentView = v
        p.orderFrontRegardless()
        panel = p
    }

    var visible: Bool { panel?.isVisible ?? false }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}
