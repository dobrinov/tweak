import AppKit

/// After you pick what to record: the area stays on screen with handles so you can
/// move and resize it (or drag a new one), and nothing records until you click Record.
final class RecordArea {
    static var current: RecordArea?

    /// Quartz, global. The screen it's on bounds it.
    var rect: CGRect
    let screen: NSScreen
    private let completion: (CGRect?) -> Void
    private var window: KeyWindow?
    private var bar: RecordAreaBar?

    static func start(rect: CGRect, completion: @escaping (CGRect?) -> Void) {
        current?.finish(nil)
        let center = Geometry.cocoa(rect)
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: center.midX, y: center.midY)) } ?? NSScreen.main!
        let a = RecordArea(rect: rect, screen: screen, completion: completion)
        current = a
        a.show()
    }

    private init(rect: CGRect, screen: NSScreen, completion: @escaping (CGRect?) -> Void) {
        self.screen = screen
        self.completion = completion
        let bounds = Geometry.quartz(screen.frame)
        let r = rect.integral.intersection(bounds)
        self.rect = r.isNull || r.width < 16 || r.height < 16 ? bounds.insetBy(dx: bounds.width / 4, dy: bounds.height / 4) : r
    }

    var bounds: CGRect { Geometry.quartz(screen.frame) }

    private func show() {
        let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .screenSaver
        w.acceptsMouseMovedEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.hasShadow = false
        w.setFrame(screen.frame, display: false)
        w.contentView = RecordAreaView(area: self)
        w.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKey()
        window = w
        let b = RecordAreaBar(area: self)
        bar = b
        changed()
    }

    func changed() {
        window?.contentView?.needsDisplay = true
        bar?.place()
    }

    func record() { finish(rect.integral) }
    func cancel() { finish(nil) }

    private func finish(_ result: CGRect?) {
        bar?.close()
        bar = nil
        window?.orderOut(nil)
        window = nil
        if RecordArea.current === self { RecordArea.current = nil }
        completion(result)
    }
}

/// Dims the screen around the area and lets you move it, resize it from its edges
/// and corners, or drag out a new one.
final class RecordAreaView: NSView {
    private weak var area: RecordArea?

    private enum Grab { case none, move, new(CGPoint), edges(left: Bool, right: Bool, top: Bool, bottom: Bool) }
    private var grab = Grab.none
    private var start = CGPoint.zero
    private var startRect = CGRect.zero
    private static let handle: CGFloat = 10

    init(area: RecordArea) {
        self.area = area
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }

    private func global(_ e: NSEvent) -> CGPoint {
        Geometry.quartz(window?.convertPoint(toScreen: e.locationInWindow) ?? NSEvent.mouseLocation)
    }

    private func local(_ r: CGRect) -> NSRect {
        guard let window else { return .zero }
        let c = Geometry.cocoa(r)
        return NSRect(origin: window.convertPoint(fromScreen: c.origin), size: c.size)
    }

    /// What a press at `p` would grab. Quartz: top is minY.
    private func hit(_ p: CGPoint) -> Grab {
        guard let r = area?.rect else { return .none }
        let h = Self.handle
        let outer = r.insetBy(dx: -h, dy: -h)
        guard outer.contains(p) else { return .new(p) }
        let left = abs(p.x - r.minX) <= h, right = abs(p.x - r.maxX) <= h
        let top = abs(p.y - r.minY) <= h, bottom = abs(p.y - r.maxY) <= h
        if left || right || top || bottom { return .edges(left: left, right: right, top: top, bottom: bottom) }
        return r.contains(p) ? .move : .new(p)
    }

    private func cursor(for g: Grab) -> NSCursor {
        switch g {
        case .move: return .openHand
        case .new: return .crosshair
        case .none: return .arrow
        case .edges(let l, let r, let t, let b):
            if (l || r) && !(t || b) { return .resizeLeftRight }
            if (t || b) && !(l || r) { return .resizeUpDown }
            return .crosshair
        }
    }

    override func cursorUpdate(with event: NSEvent) { cursor(for: hit(global(event))).set() }
    override func mouseMoved(with event: NSEvent) { cursor(for: hit(global(event))).set() }

    override func mouseDown(with e: NSEvent) {
        guard let area else { return }
        start = global(e)
        startRect = area.rect
        grab = hit(start)
        if case .move = grab { NSCursor.closedHand.set() }
        if e.clickCount == 2, case .move = grab { area.record() }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let area else { return }
        let p = global(e)
        let b = area.bounds
        let dx = p.x - start.x, dy = p.y - start.y
        var r = startRect
        let minSize: CGFloat = 32
        switch grab {
        case .none: return
        case .move:
            r.origin.x = min(max(b.minX, startRect.minX + dx), b.maxX - r.width)
            r.origin.y = min(max(b.minY, startRect.minY + dy), b.maxY - r.height)
        case .new(let s):
            let q = CGPoint(x: min(max(p.x, b.minX), b.maxX), y: min(max(p.y, b.minY), b.maxY))
            r = CGRect(x: min(s.x, q.x), y: min(s.y, q.y), width: abs(q.x - s.x), height: abs(q.y - s.y))
            guard r.width >= 4 || r.height >= 4 else { return }
        case .edges(let l, let rt, let t, let bt):
            var minX = startRect.minX, maxX = startRect.maxX, minY = startRect.minY, maxY = startRect.maxY
            if l { minX = min(max(b.minX, minX + dx), maxX - minSize) }
            if rt { maxX = max(min(b.maxX, maxX + dx), minX + minSize) }
            if t { minY = min(max(b.minY, minY + dy), maxY - minSize) }
            if bt { maxY = max(min(b.maxY, maxY + dy), minY + minSize) }
            r = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        area.rect = r.integral
        area.changed()
    }

    override func mouseUp(with e: NSEvent) {
        guard let area else { return }
        if case .new = grab, area.rect.width < 16 || area.rect.height < 16 { area.rect = startRect; area.changed() }
        grab = .none
        cursor(for: hit(global(e))).set()
    }

    override func rightMouseDown(with event: NSEvent) { area?.cancel() }

    override func keyDown(with e: NSEvent) {
        guard let area else { return }
        switch Int(e.keyCode) {
        case 53: area.cancel()                 // esc
        case 36, 76: area.record()             // return
        case 123, 124, 125, 126:               // arrows nudge; ⇧ resizes
            let step: CGFloat = e.modifierFlags.contains(.option) ? 10 : 1
            let d: (CGFloat, CGFloat) = [123: (-step, 0), 124: (step, 0), 125: (0, step), 126: (0, -step)][Int(e.keyCode)]!
            var r = area.rect
            if e.modifierFlags.contains(.shift) { r.size.width = max(32, r.width + d.0); r.size.height = max(32, r.height + d.1) }
            else { r.origin.x += d.0; r.origin.y += d.1 }
            area.rect = r.intersection(area.bounds)
            area.changed()
        default: break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let area else { return }
        let hole = local(area.rect)
        let path = NSBezierPath(rect: bounds)
        path.append(NSBezierPath(rect: hole))
        path.windingRule = .evenOdd
        NSColor(calibratedWhite: 0.05, alpha: 0.45).setFill()
        path.fill()

        NSColor.systemRed.setStroke()
        let border = NSBezierPath(rect: hole.insetBy(dx: -1, dy: -1))
        border.lineWidth = 2
        border.setLineDash([6, 4], count: 2, phase: 0)
        border.stroke()

        // Handles on the corners and edge midpoints.
        let s: CGFloat = 9
        for x in [hole.minX, hole.midX, hole.maxX] {
            for y in [hole.minY, hole.midY, hole.maxY] where !(x == hole.midX && y == hole.midY) {
                let h = NSRect(x: x - s / 2, y: y - s / 2, width: s, height: s)
                NSColor.white.setFill()
                NSBezierPath(roundedRect: h, xRadius: 2, yRadius: 2).fill()
                NSColor.systemRed.setStroke()
                let o = NSBezierPath(roundedRect: h, xRadius: 2, yRadius: 2)
                o.lineWidth = 1.5
                o.stroke()
            }
        }

        let text = "\(Int(area.rect.width)) × \(Int(area.rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        var chip = NSRect(x: hole.minX - 1, y: hole.maxY + 8, width: size.width + 16, height: 24)
        if chip.maxY > bounds.maxY - 4 { chip.origin.y = hole.maxY - 32 }
        chip.origin.x = max(4, min(chip.minX, bounds.maxX - chip.width - 4))
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: chip, xRadius: 6, yRadius: 6).fill()
        str.draw(at: NSPoint(x: chip.minX + 8, y: chip.minY + (24 - size.height) / 2))
    }
}

/// Record / Cancel under the area (or inside it when it reaches the bottom of the screen).
final class RecordAreaBar {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private weak var area: RecordArea?
    private let panel: Panel

    init(area: RecordArea) {
        self.area = area
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true

        let record = Pill("Record", style: .primary, symbol: "record.circle.fill", shortcut: "↵") { [weak area] in area?.record() }
        let cancel = Pill("Cancel", style: .secondary, size: .small) { [weak area] in area?.cancel() }
        var extras: [String] = []
        if Recorder.showClicks { extras.append("clicks") }
        if Recorder.showKeys { extras.append("keys") }
        let hint = label("Drag to move · edges to resize" + (extras.isEmpty ? "" : " · shows \(extras.joined(separator: " and "))"),
                         size: 12, color: Theme.text2)
        let row = NSStackView(views: [hint, cancel, record])
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        let bg = Box(fill: Theme.dynamic(0x17181A, 0x17181A), stroke: Theme.dynamic(0x2E3138, 0x2E3138), radius: 24)
        bg.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bg.leadingAnchor), row.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            row.topAnchor.constraint(equalTo: bg.topAnchor), row.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
            bg.heightAnchor.constraint(equalToConstant: 48),
        ])
        panel.contentView = bg
        panel.orderFrontRegardless()
    }

    func place() {
        guard let area, let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let r = Geometry.cocoa(area.rect)
        let vis = area.screen.visibleFrame
        var origin = NSPoint(x: r.midX - size.width / 2, y: r.minY - 48 - 14)
        if origin.y < vis.minY + 8 { origin.y = r.minY + 14 }           // no room below: inside, at the bottom
        if origin.y < vis.minY + 8 { origin.y = vis.minY + 8 }
        origin.x = max(vis.minX + 8, min(origin.x, vis.maxX - size.width - 8))
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: size.width, height: 48)), display: true)
    }

    func close() { panel.orderOut(nil) }
}
