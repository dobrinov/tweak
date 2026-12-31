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
/// Cancel and Record, and a field to have Claude do the demo instead. Nothing is
/// recorded until one of the two.
final class DemoSetup: NSObject, NSTextFieldDelegate {
    static var current: DemoSetup?

    private(set) var targets: [DemoTarget] = []
    var onRecord: (([DemoTarget]) -> Void)?
    /// Let Claude do it: what the demo should show.
    var onInstruct: (([DemoTarget], String) -> Void)?
    var onAddApp: (() -> Void)?
    var onCancel: (() -> Void)?

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }   // for the instruction; the app you picked stays active
    }
    private let panel: Panel
    private let names = label("", size: 13, weight: .semibold, color: .white)
    private var borders: [NSWindow] = []
    private var follow: Timer?
    private let field = NSTextField(string: "")
    private var go: Pill!

    init(first: DemoTarget?, instruction: String = "") {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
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

        // Or tell Claude what to show.
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .white
        field.placeholderAttributedString = NSAttributedString(string: "Or tell Claude what to show: “create an invoice”", attributes: [
            .foregroundColor: NSColor(white: 0.6, alpha: 1), .font: NSFont.systemFont(ofSize: 13)])
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.stringValue = instruction
        field.delegate = self
        field.setAccessibilityLabel("What Claude should show")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        go = Pill("Let Claude do it", style: .secondary, symbol: "sparkles", shortcut: "↵", size: .small) { [weak self] in self?.instruct() }
        go.isEnabled = !instruction.isEmpty
        let box = Box(fill: Theme.dynamic(0x24262B, 0x24262B), stroke: Theme.dynamic(0x3D4047, 0x3D4047), radius: 9)
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(field)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 30),
            field.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        let ask = NSStackView(views: [box, go])
        ask.spacing = 10
        ask.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [icon, text, addApp, cancel, record])
        row.spacing = 10
        row.setCustomSpacing(16, after: text)
        row.translatesAutoresizingMaskIntoConstraints = false
        let bg = Box(fill: Theme.dynamic(0x17181A, 0x17181A), stroke: Theme.dynamic(0x2E3138, 0x2E3138), radius: 18)
        bg.addSubview(row)
        bg.addSubview(ask)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 16), row.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: bg.topAnchor, constant: 10), row.heightAnchor.constraint(equalToConstant: 32),
            ask.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 12), ask.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -12),
            ask.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 10), ask.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -12),
            bg.widthAnchor.constraint(greaterThanOrEqualToConstant: 560),
        ])
        panel.contentView = bg
        guard let first else { return }   // a preview
        add(first)
        panel.makeKey()
        panel.makeFirstResponder(field)
        follow = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.drawBorders() }
    }

    var instruction: String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func instruct() {
        guard !instruction.isEmpty, !targets.isEmpty else { return }
        onInstruct?(targets, instruction)
    }

    func controlTextDidChange(_ n: Notification) { go.isEnabled = !instruction.isEmpty }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): instruct(); return true
        case #selector(NSResponder.cancelOperation(_:)): onCancel?(); return true
        default: return false
        }
    }

    static func renderPreviews(to folder: String) {
        for (name, text) in [("demo-setup", ""), ("demo-setup-instruction", "create an invoice for Acme and send it")] {
            let s = DemoSetup(first: nil, instruction: text)
            s.names.stringValue = "Demo of Chrome · page + Simulator · iOS"
            if let v = s.panel.contentView {
                renderPNG(v, appearance: NSAppearance(named: .darkAqua), to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            }
        }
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
        panel.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.maxY - size.height - 10, width: size.width, height: size.height), display: true)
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
