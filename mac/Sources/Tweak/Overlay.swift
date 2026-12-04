import AppKit

enum PickPurpose {
    case comment(ask: Bool)
    case screenshot
    case record
    case demo      // pick the app a demo records

    var verb: String {
        switch self {
        case .comment(let ask): return ask ? "Ask" : "Comment"
        case .screenshot: return "Screenshot"
        case .record: return "Record"
        case .demo: return "Record a demo"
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
    /// Called when picking starts or ends, or Comment/Ask flips, so the menu bar icon can follow.
    static var onChange: (() -> Void)?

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
    var windowMode = false   // the toolbar's Window button: like holding ⌥ until you pick

    private var stack: [AXUIElement] = []      // ↑ walks up, ↓ comes back
    private var hoverWindow: ScreenWindow?
    private var lastQuery = Date.distantPast
    private var trailing: Timer?
    private var monitors: [Any] = []
    private var toolbar: PickToolbar?

    /// A speech bubble while commenting (with a ? when asking), a crosshair for captures.
    var cursor: NSCursor {
        if case .comment = purpose { return BubbleCursor.get(ask: ask) }
        return .crosshair
    }

    static func start(_ purpose: PickPurpose, completion: @escaping (PickResult?) -> Void) {
        current?.finish(nil)
        let o = Overlay(purpose: purpose, completion: completion)
        current = o
        o.show()
        onChange?()
    }

    init(purpose: PickPurpose, completion: @escaping (PickResult?) -> Void) {
        self.purpose = purpose
        if case .comment(let a) = purpose { ask = a } else { ask = false }
        if case .demo = purpose { windowMode = true }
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
        cursor.push()
        let bar = PickToolbar(overlay: self)
        toolbar = bar
        bar.show(on: NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)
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
        toolbar?.close()
        toolbar = nil
        for w in windows { w.orderOut(nil) }
        windows = []
        if Overlay.current === self { Overlay.current = nil }
        Overlay.onChange?()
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
        toolbar?.follow(NSEvent.mouseLocation)
        if case .demo = purpose {
            stack = []
            highlight = hoverWindow.map { DemoTarget.captureRect(of: $0) }
            label = hoverWindow.map { "\($0.app) · \(DemoTarget.kindName(of: $0))" } ?? ""
        } else if optionDown || windowMode || !Inspector.trusted {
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

    /// One level up or down. Wrappers the same size as what's highlighted are skipped,
    /// so every step changes the box you see.
    func walk(up: Bool) {
        guard let top = stack.last else { return }
        let start = Inspector.frame(top)
        if up {
            var cur = top, added = 0
            repeat {
                guard let p = Inspector.parent(cur), Inspector.string(p, kAXRoleAttribute) != "AXWindow" else { break }
                stack.append(p)
                added += 1
                cur = p
            } while Inspector.frame(cur) == start && added < 12
            // Nothing bigger above it: stay where we were.
            if Inspector.frame(cur) == start { stack.removeLast(added); return }
        } else {
            guard stack.count > 1 else { return }
            stack.removeLast()
            while stack.count > 1, let f = Inspector.frame(stack[stack.count - 1]), let below = Inspector.frame(stack[stack.count - 2]), f == below {
                stack.removeLast()
            }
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
        if case .demo = purpose {
            dragRect = nil
            if let w = hoverWindow ?? Inspector.window(at: p) {
                finish(PickResult(picked: Inspector.pickWindow(w), kind: .window, window: w, ask: false))
            }
            return
        }
        if let r = dragRect, r.width >= 8, r.height >= 8 {
            dragRect = nil
            let picked = Inspector.pickArea(r)
            finish(PickResult(picked: picked, kind: .area, window: Inspector.window(at: CGPoint(x: r.midX, y: r.midY)), ask: ask))
            return
        }
        dragRect = nil
        if !windowMode, let el = stack.last, let w = hoverWindow {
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
            if case .comment = purpose { setAsk(!ask) }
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

    func toggleWindowMode() {
        windowMode.toggle()
        toolbar?.refresh()
        hover(at: Geometry.quartz(NSEvent.mouseLocation))
    }

    func setAsk(_ value: Bool) {
        ask = value
        cursor.set()
        Overlay.onChange?()
        toolbar?.refresh()
        redraw()
    }

    var hint: String {
        var parts = ["Click anything", "drag for an area", "W window", "F whole screen", "↑↓ or scroll: parent / child"]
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

    override func cursorUpdate(with event: NSEvent) { (overlay?.cursor ?? .crosshair).set() }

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

    /// Scrolling walks the hierarchy like ↑/↓: away from you is the parent, towards you
    /// the child. A trackpad needs a little travel per step; momentum is ignored.
    private var scrolled: CGFloat = 0
    override func scrollWheel(with e: NSEvent) {
        guard let overlay, e.momentumPhase.isEmpty else { return }
        if e.phase == .began { scrolled = 0 }
        let away = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY
        guard away != 0 else { return }
        if !e.hasPreciseScrollingDeltas {          // a mouse wheel: one notch, one level
            overlay.walk(up: away > 0)
            return
        }
        if (scrolled > 0) != (away > 0) { scrolled = 0 }  // changed direction
        scrolled += away
        while abs(scrolled) >= 18 {
            overlay.walk(up: scrolled > 0)
            scrolled -= scrolled > 0 ? 18 : -18
        }
    }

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
}

enum Theme {
    static let accent = NSColor(srgbRed: 0xC2 / 255.0, green: 0x41 / 255.0, blue: 0x0C / 255.0, alpha: 1)
    static let green = NSColor(srgbRed: 0x3F / 255.0, green: 0xB9 / 255.0, blue: 0x50 / 255.0, alpha: 1)
    static let ink = NSColor(srgbRed: 0x17 / 255.0, green: 0x18 / 255.0, blue: 0x1A / 255.0, alpha: 1)
}

// MARK: the cursor

enum BubbleCursor {
    private static var cache: [Bool: NSCursor] = [:]

    /// An orange speech bubble; the tip of its tail is the point you click.
    static func get(ask: Bool) -> NSCursor {
        if let c = cache[ask] { return c }
        let size = NSSize(width: 30, height: 30)
        let image = NSImage(size: size, flipped: false) { _ in
            let body = NSBezierPath(roundedRect: NSRect(x: 6, y: 9, width: 22, height: 18), xRadius: 9, yRadius: 9)
            let tail = NSBezierPath()
            tail.move(to: NSPoint(x: 2, y: 2))          // the hotspot
            tail.line(to: NSPoint(x: 14, y: 10))
            tail.line(to: NSPoint(x: 8, y: 15))
            tail.close()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            NSGraphicsContext.saveGraphicsState()
            shadow.set()
            NSColor.white.setStroke()
            for p in [body, tail] { p.lineWidth = 3; p.lineJoinStyle = .round; p.stroke() }
            NSGraphicsContext.restoreGraphicsState()
            Theme.accent.setFill()
            body.fill()
            tail.fill()
            NSColor.white.setFill()
            if ask {
                let q = NSAttributedString(string: "?", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .heavy), .foregroundColor: NSColor.white])
                let qs = q.size()
                q.draw(at: NSPoint(x: 17 - qs.width / 2, y: 18 - qs.height / 2))
            } else {
                for i in 0..<3 {
                    NSBezierPath(ovalIn: NSRect(x: 11.5 + CGFloat(i) * 4.5, y: 16.5, width: 3, height: 3)).fill()
                }
            }
            return true
        }
        let c = NSCursor(image: image, hotSpot: NSPoint(x: 2, y: 28))   // top-left origin
        cache[ask] = c
        return c
    }
}

// MARK: the toolbar

/// The bar at the bottom of the screen while picking: what you're doing, Edit | Ask,
/// the other ways to pick, and a way out. It floats above the dimmed screen and
/// never takes the keyboard from the picker.
final class PickToolbar {
    fileprivate final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private weak var overlay: Overlay?
    fileprivate let panel: Panel
    private var modeSwitch: ModeSwitch?
    private var windowButton: Pill?
    private let title = label("", size: 13, weight: .semibold)
    private let icon = symbol("bubble.left.fill", size: 13, weight: .semibold, color: Theme.accent)
    private var screen: NSScreen?

    init(overlay: Overlay) {
        self.overlay = overlay
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hidesOnDeactivate = false

        var views: [NSView] = [icon, title]
        if case .comment = overlay.purpose {
            let m = ModeSwitch(["Edit", "Ask"])
            m.onChange = { [weak overlay] i in overlay?.setAsk(i == 1) }
            m.toolTip = "⇥ switches"
            modeSwitch = m
            views.append(m)
        }
        if case .demo = overlay.purpose {
            views.append(PickToolbar.divider())
            views.append(label("Click the app to record: a browser records its page, a simulator its phone", size: 12.5, color: Theme.text2))
            views.append(Pill("Esc", style: .secondary, size: .small) { [weak overlay] in overlay?.finish(nil) })
        } else {
        views.append(PickToolbar.divider())
        views.append(label("Click or drag", size: 12.5, color: Theme.text2))
        views.append(PickToolbar.key("↑↓ / scroll", "parent / child"))
        views.append(PickToolbar.divider())
        let w = Pill("Window", style: .plain, shortcut: "W", size: .small) { [weak overlay] in overlay?.toggleWindowMode() }
        w.toolTip = "Pick a whole window: click this, then the window (or press W over it)"
        windowButton = w
        views.append(w)
        views.append(Pill("Screen", style: .plain, shortcut: "F", size: .small) { [weak overlay] in overlay?.pickScreen() })
        views.append(Pill("Esc", style: .secondary, size: .small) { [weak overlay] in overlay?.finish(nil) })
        }

        let row = NSStackView(views: views)
        row.spacing = 10
        row.setCustomSpacing(6, after: icon)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        let bar = Box(fill: Theme.dynamic(0x17181A, 0x17181A), stroke: Theme.dynamic(0x2E3138, 0x2E3138), radius: 24)
        bar.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            row.topAnchor.constraint(equalTo: bar.topAnchor),
            row.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 48),
        ])
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = bar
        refresh()
    }

    private static func divider() -> NSView {
        let d = Box(fill: Theme.dynamic(0x33363D, 0x33363D))
        d.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([d.widthAnchor.constraint(equalToConstant: 1), d.heightAnchor.constraint(equalToConstant: 20)])
        return d
    }

    private static func key(_ keys: String, _ text: String) -> NSView {
        let s = NSStackView(views: [label(keys, size: 12, color: Theme.text, mono: true), label(text, size: 12.5, color: Theme.text2)])
        s.spacing = 5
        return s
    }

    func refresh() {
        guard let o = overlay else { return }
        if case .comment = o.purpose { title.stringValue = o.ask ? "Ask" : "Comment" } else { title.stringValue = o.purpose.verb }
        windowButton?.isOn = o.windowMode
        let name: String
        switch o.purpose {
        case .comment: name = o.ask ? "questionmark.bubble.fill" : "bubble.left.fill"
        case .screenshot: name = "camera.fill"
        case .record: name = "record.circle"
        case .demo: name = "play.rectangle"
        }
        icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        modeSwitch?.selected = o.ask ? 1 : 0
        if let screen { place(on: screen) }
    }

    func show(on screen: NSScreen?) {
        guard let screen else { return }
        place(on: screen)
        panel.orderFrontRegardless()
    }

    /// Keep it on the screen the mouse is on.
    func follow(_ mouse: NSPoint) {
        guard let s = NSScreen.screens.first(where: { $0.frame.contains(mouse) }), s != screen else { return }
        place(on: s)
    }

    private func place(on s: NSScreen) {
        screen = s
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let vis = s.visibleFrame
        panel.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.minY + 24, width: size.width, height: 48), display: true)
    }

    func close() { panel.orderOut(nil) }
}

extension PickToolbar {
    static func renderPreviews(to folder: String) {
        for (name, purpose, ask) in [("comment", PickPurpose.comment(ask: false), false), ("ask", .comment(ask: true), true), ("screenshot", .screenshot, false)] {
            let o = Overlay(purpose: purpose) { _ in }
            o.ask = ask
            let bar = PickToolbar(overlay: o)
            if let v = bar.panel.contentView {
                renderPNG(v, appearance: NSAppearance(named: .darkAqua), to: URL(fileURLWithPath: folder).appendingPathComponent("toolbar-\(name).png"))
            }
        }
        for ask in [false, true] {
            let img = BubbleCursor.get(ask: ask).image
            let v = NSImageView(image: img)
            v.frame = NSRect(x: 0, y: 0, width: 120, height: 120)
            v.imageScaling = .scaleProportionallyUpOrDown
            if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("cursor-\(ask ? "ask" : "comment").png"))
            }
        }
    }
}
