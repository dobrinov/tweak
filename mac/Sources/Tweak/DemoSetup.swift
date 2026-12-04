import AppKit

/// An app a demo records. A browser is recorded as its page area (no toolbar or tabs),
/// a phone simulator or emulator, or any other app, as its window.
struct DemoTarget {
    let pid: pid_t
    let app: String
    let bundleId: String?
    let device: String       // web | mobile | desktop
    let platform: String?

    init(window w: ScreenWindow) {
        pid = w.pid
        app = w.app
        bundleId = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier
        (device, platform) = DemoRecorder.device(bundleId: bundleId, app: w.app)
    }

    /// The app's frontmost window, if it still has one on screen.
    var window: ScreenWindow? { Inspector.windows().first { $0.pid == pid } }

    /// What gets recorded of a window: a browser's page area, otherwise the whole window.
    static func captureRect(of w: ScreenWindow) -> CGRect {
        guard let b = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier, Browser.isBrowser(b),
              let (el, _) = Inspector.element(at: CGPoint(x: w.frame.midX, y: w.frame.midY)) else { return w.frame }
        // The outermost web area: an iframe has its own one inside the page's.
        var page: CGRect?
        var cur: AXUIElement? = el
        var depth = 0
        while let c = cur, depth < 80 {
            if Inspector.string(c, kAXRoleAttribute) == "AXWebArea", let f = Inspector.frame(c), f.width > 100, f.height > 100 { page = f }
            cur = Inspector.parent(c)
            depth += 1
        }
        guard let p = page?.intersection(w.frame), !p.isNull, p.width > 100, p.height > 100 else { return w.frame }
        return p
    }

    static func kindName(of w: ScreenWindow) -> String {
        let b = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier
        switch DemoRecorder.device(bundleId: b, app: w.app).0 {
        case "web": return "records the page"
        case "mobile": return "records the phone"
        default: return "records the window"
        }
    }

    var title: String {
        switch device {
        case "web": return "\(app) · page"
        case "mobile": return "\(app) · \(platform ?? "phone")"
        default: return app
        }
    }
}

/// Before a demo records: what will be recorded, outlined on screen, with Add app,
/// Cancel and Record. Nothing is recorded until Record.
final class DemoSetup {
    static var current: DemoSetup?

    private(set) var targets: [DemoTarget] = []
    var onRecord: (([DemoTarget]) -> Void)?
    var onAddApp: (() -> Void)?
    var onCancel: (() -> Void)?

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
    }
    private let panel: Panel
    private let names = label("", size: 13, weight: .semibold, color: .white)
    private var borders: [NSWindow] = []
    private var follow: Timer?

    init(first: DemoTarget) {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true

        let icon = symbol("play.rectangle.fill", size: 14, weight: .semibold, color: Theme.green)
        let hint = label("Add another app to hand off between browser and phone", size: 12, color: NSColor(white: 0.72, alpha: 1))
        let text = NSStackView(views: [names, hint])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        let addApp = Pill("Add app", style: .plain, symbol: "plus", size: .small) { [weak self] in self?.onAddApp?() }
        let cancel = Pill("Cancel", style: .secondary, size: .small) { [weak self] in self?.onCancel?() }
        let record = Pill("Record", style: .primary, symbol: "record.circle.fill", shortcut: Hotkeys.shared.shortcut(for: .demo)?.display, size: .small) { [weak self] in
            guard let self else { return }
            self.onRecord?(self.targets)
        }
        let row = NSStackView(views: [icon, text, addApp, cancel, record])
        row.spacing = 10
        row.setCustomSpacing(16, after: text)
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
        add(first)
        follow = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.drawBorders() }
    }

    func add(_ t: DemoTarget) {
        targets.removeAll { $0.pid == t.pid }
        targets.append(t)
        names.stringValue = "Demo of " + targets.map(\.title).joined(separator: " + ")
        place()
        drawBorders()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
        for b in borders { b.orderOut(nil) }
    }

    func show() {
        panel.orderFrontRegardless()
        drawBorders()
    }

    func close() {
        follow?.invalidate()
        hide()
        borders = []
        if DemoSetup.current === self { DemoSetup.current = nil }
    }

    private func place() {
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        let vis = screen.visibleFrame
        panel.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.maxY - 48 - 10, width: size.width, height: 48), display: true)
    }

    /// A green outline around what each app will record, following the windows as they move.
    private func drawBorders() {
        guard panel.isVisible else { return }
        let rects = targets.compactMap { $0.window }.map { DemoTarget.captureRect(of: $0) }
        while borders.count < rects.count {
            let b = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            b.isOpaque = false
            b.backgroundColor = .clear
            b.ignoresMouseEvents = true
            b.level = .statusBar
            b.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            b.hasShadow = false
            b.contentView = OutlineView()
            borders.append(b)
        }
        for (i, b) in borders.enumerated() {
            if i < rects.count {
                b.setFrame(Geometry.cocoa(rects[i]).insetBy(dx: -3, dy: -3), display: true)
                b.orderFrontRegardless()
            } else {
                b.orderOut(nil)
            }
        }
    }
}

final class OutlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Theme.green.setStroke()
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 6, yRadius: 6)
        p.lineWidth = 3
        p.setLineDash([8, 5], count: 2, phase: 0)
        p.stroke()
    }
}
