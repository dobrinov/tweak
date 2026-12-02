import AppKit

enum PickPurpose {
    case comment(ask: Bool)
    case screenshot
    case record

    var verb: String {
        switch self {
        case .comment(let ask): return ask ? "Ask" : "Comment"
        case .screenshot: return "Screenshot"
        case .record: return "Record"
        }
    }
}

enum PickKind { case element, area, window, screen }

struct PickResult {
    var picked: Picked
    var kind: PickKind
    var window: ScreenWindow?
    var ask: Bool
}

enum Geometry {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Cocoa (bottom-left origin) ⇄ Quartz (top-left origin), both global.
    static func quartz(_ p: NSPoint) -> CGPoint { CGPoint(x: p.x, y: primaryHeight - p.y) }
    static func quartz(_ r: NSRect) -> CGRect { CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height) }
    static func cocoa(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height) }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The see-through layer over every screen while you pick something.
final class Overlay {
    static var current: Overlay?

    let purpose: PickPurpose
    var ask: Bool
    let completion: (PickResult?) -> Void
    private var windows: [KeyWindow] = []

    // state shown by the views (Quartz coordinates)
    var highlight: CGRect?
    var label: String = ""
    var dragStart: CGPoint?
    var dragRect: CGRect?
    var optionDown = false

    private var stack: [AXUIElement] = []      // ↑ walks up, ↓ comes back
    private var hoverWindow: ScreenWindow?
    private var lastQuery = Date.distantPast
    private var trailing: Timer?
    private var monitors: [Any] = []

    static func start(_ purpose: PickPurpose, completion: @escaping (PickResult?) -> Void) {
        current?.finish(nil)
        let o = Overlay(purpose: purpose, completion: completion)
        current = o
        o.show()
    }

    init(purpose: PickPurpose, completion: @escaping (PickResult?) -> Void) {
        self.purpose = purpose
        if case .comment(let a) = purpose { ask = a } else { ask = false }
        self.completion = completion
    }

    private func show() {
        for screen in NSScreen.screens {
            let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.level = .screenSaver
            w.ignoresMouseEvents = false
            w.acceptsMouseMovedEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            w.hasShadow = false
            w.setFrame(screen.frame, display: false)
            let v = OverlayView(overlay: self)
            w.contentView = v
            w.orderFrontRegardless()
            windows.append(w)
        }
        NSApp.activate(ignoringOtherApps: true)
        let mouse = NSEvent.mouseLocation
        (windows.first { $0.frame.contains(mouse) } ?? windows.first)?.makeKey()
        NSCursor.crosshair.push()
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            self?.optionChanged(e.modifierFlags.contains(.option)); return e
        } as Any)
        hover(at: Geometry.quartz(mouse))
    }

    func finish(_ result: PickResult?) {
        trailing?.invalidate()
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        NSCursor.pop()
        for w in windows { w.orderOut(nil) }
        windows = []
        if Overlay.current === self { Overlay.current = nil }
        completion(result)
    }

    func redraw() { for w in windows { w.contentView?.needsDisplay = true } }

    // MARK: hovering

    func hover(at p: CGPoint) {
        guard dragStart == nil else { return }
        let now = Date()
        if now.timeIntervalSince(lastQuery) < 0.035 {
            trailing?.invalidate()
            trailing = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: false) { [weak self] _ in self?.hover(at: Geometry.quartz(NSEvent.mouseLocation)) }
            return
        }
        lastQuery = now
        hoverWindow = Inspector.window(at: p)
        if optionDown || !Inspector.trusted {
            stack = []
            highlight = hoverWindow?.frame
            label = hoverWindow.map { "window · \($0.app)" } ?? ""
        } else if let (el, _) = Inspector.element(at: p) {
            stack = [el]
            highlight = Inspector.frame(el)
            label = Inspector.label(el)
        } else {
            stack = []
            highlight = hoverWindow?.frame
            label = hoverWindow.map { "window · \($0.app)" } ?? ""
        }
        redraw()
    }

    func optionChanged(_ down: Bool) {
        guard down != optionDown else { return }
        optionDown = down
        hover(at: Geometry.quartz(NSEvent.mouseLocation))
    }

    func walk(up: Bool) {
        guard let top = stack.last else { return }
        if up {
            guard let p = Inspector.parent(top), Inspector.string(p, kAXRoleAttribute) != "AXWindow" else { return }
            stack.append(p)
        } else {
            guard stack.count > 1 else { return }
            stack.removeLast()
        }
        if let el = stack.last {
            highlight = Inspector.frame(el)
            label = Inspector.label(el)
            redraw()
        }
    }

    // MARK: picking

    func mouseDown(at p: CGPoint) {
        dragStart = p
        dragRect = nil
    }

    func mouseDragged(to p: CGPoint) {
        guard let s = dragStart else { return }
        let r = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
        dragRect = r.width > 4 || r.height > 4 ? r : nil
        redraw()
    }

    func mouseUp(at p: CGPoint) {
        defer { dragStart = nil }
        if let r = dragRect, r.width >= 8, r.height >= 8 {
            dragRect = nil
            let picked = Inspector.pickArea(r)
            finish(PickResult(picked: picked, kind: .area, window: Inspector.window(at: CGPoint(x: r.midX, y: r.midY)), ask: ask))
            return
        }
        dragRect = nil
        if let el = stack.last, let w = hoverWindow {
            finish(PickResult(picked: Inspector.pick(el, window: w), kind: .element, window: w, ask: ask))
        } else if let w = hoverWindow ?? Inspector.window(at: p) {
            finish(PickResult(picked: Inspector.pickWindow(w), kind: .window, window: w, ask: ask))
        }
    }

    func pickWindowUnderMouse() {
        let p = Geometry.quartz(NSEvent.mouseLocation)
        guard let w = Inspector.window(at: p) else { return }
        finish(PickResult(picked: Inspector.pickWindow(w), kind: .window, window: w, ask: ask))
    }

    func pickScreen() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let r = Geometry.quartz(screen.frame)
        var picked = Inspector.pickArea(r)
        picked.label = "whole screen"
        finish(PickResult(picked: picked, kind: .screen, window: nil, ask: ask))
    }

    func key(_ e: NSEvent) {
        switch Int(e.keyCode) {
        case 53: finish(nil)                       // esc
        case 126: walk(up: true)                   // ↑
        case 125: walk(up: false)                  // ↓
        case 48:                                   // tab
            if case .comment = purpose { ask.toggle(); redraw() }
        case 36, 76:                               // return: pick what's highlighted
            mouseUp(at: Geometry.quartz(NSEvent.mouseLocation))
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "w": pickWindowUnderMouse()
            case "f": pickScreen()
            default: break
            }
        }
    }

    var hint: String {
        var parts = ["Click anything", "drag for an area", "W window", "F whole screen", "↑↓ parent / child"]
        if case .comment = purpose { parts.append("⇥ \(ask ? "Ask" : "Edit")") }
        parts.append("esc")
        return "\(purpose.verb):  " + parts.joined(separator: "  ·  ")
    }
}

final class OverlayView: NSView {
    weak var overlay: Overlay?
    private var tracking: NSTrackingArea?

    init(overlay: Overlay) {
        self.overlay = overlay
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }

    private func global(_ e: NSEvent) -> CGPoint {
        Geometry.quartz(window?.convertPoint(toScreen: e.locationInWindow) ?? NSEvent.mouseLocation)
    }

    override func mouseMoved(with e: NSEvent) {
        window?.makeKey()
        overlay?.hover(at: global(e))
    }
    override func mouseDown(with e: NSEvent) { overlay?.mouseDown(at: global(e)) }
    override func mouseDragged(with e: NSEvent) { overlay?.mouseDragged(to: global(e)) }
    override func mouseUp(with e: NSEvent) { overlay?.mouseUp(at: global(e)) }
    override func rightMouseDown(with e: NSEvent) { overlay?.finish(nil) }
    override func keyDown(with e: NSEvent) { overlay?.key(e) }

    /// A Quartz global rect in this view's coordinates.
    private func local(_ r: CGRect) -> NSRect {
        guard let window else { return .zero }
        let screenRect = Geometry.cocoa(r)
        return NSRect(origin: window.convertPoint(fromScreen: screenRect.origin), size: screenRect.size)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let o = overlay else { return }
        let accent = Theme.accent
        let target = o.dragRect ?? o.highlight
        let dim = NSColor(calibratedWhite: 0.05, alpha: o.dragRect != nil ? 0.45 : 0.32)

        let path = NSBezierPath(rect: bounds)
        var hole: NSRect?
        if let t = target {
            let h = local(t).intersection(bounds)
            if !h.isNull { hole = h; path.append(NSBezierPath(rect: h)); path.windingRule = .evenOdd }
        }
        dim.setFill()
        path.fill()

        if let h = hole {
            accent.setStroke()
            let border = NSBezierPath(rect: h.insetBy(dx: -1, dy: -1))
            border.lineWidth = 2
            border.stroke()
            let text = o.dragRect != nil ? "\(Int(o.dragRect!.width)) × \(Int(o.dragRect!.height))" : o.label
            if !text.isEmpty { drawChip(text, near: h) }
        }

        // the hint bar on the screen with the mouse
        if let window, window.frame.contains(NSEvent.mouseLocation) {
            drawHint(o.hint)
        }
    }

    private func drawChip(_ text: String, near r: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        var box = NSRect(x: r.minX - 1, y: r.maxY + 6, width: size.width + 16, height: 24)
        if box.maxY > bounds.maxY - 4 { box.origin.y = r.minY - 30 }
        if box.minY < 4 { box.origin.y = r.maxY - 30 }
        box.origin.x = max(4, min(box.minX, bounds.maxX - box.width - 4))
        Theme.accent.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        s.draw(at: NSPoint(x: box.minX + 8, y: box.minY + (24 - size.height) / 2))
    }

    private func drawHint(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor(white: 0.95, alpha: 1)]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        let box = NSRect(x: bounds.midX - size.width / 2 - 18, y: 28, width: size.width + 36, height: 40)
        NSColor(calibratedRed: 0.09, green: 0.094, blue: 0.10, alpha: 0.95).setFill()
        NSBezierPath(roundedRect: box, xRadius: 20, yRadius: 20).fill()
        s.draw(at: NSPoint(x: box.minX + 18, y: box.minY + (40 - size.height) / 2))
    }
}

enum Theme {
    static let accent = NSColor(srgbRed: 0xC2 / 255.0, green: 0x41 / 255.0, blue: 0x0C / 255.0, alpha: 1)
    static let green = NSColor(srgbRed: 0x3F / 255.0, green: 0xB9 / 255.0, blue: 0x50 / 255.0, alpha: 1)
    static let ink = NSColor(srgbRed: 0x17 / 255.0, green: 0x18 / 255.0, blue: 0x1A / 255.0, alpha: 1)
}
