import AppKit

/// Small floating cards in the bottom-right corner: a capture that just happened,
/// an agent that finished. They don't take focus from the app you're in.
final class Card: NSObject {
    private static var cards: [Card] = []

    struct Button {
        var title: String
        var primary = false
        var action: () -> Void
    }

    let panel: NSPanel
    private var timer: Timer?
    private var subtitleLabel: NSTextField?
    private var hovering = false

    @discardableResult
    static func show(title: String, subtitle: String? = nil, image: NSImage? = nil, tint: NSColor? = nil,
                     buttons: [Button] = [], seconds: TimeInterval? = 8, onClick: (() -> Void)? = nil) -> Card {
        let c = Card(title: title, subtitle: subtitle, image: image, tint: tint, buttons: buttons, onClick: onClick)
        cards.append(c)
        layout()
        c.panel.orderFrontRegardless()
        if let seconds { c.dismiss(after: seconds) }
        return c
    }

    private init(title: String, subtitle: String?, image: NSImage?, tint: NSColor?, buttons: [Button], onClick: (() -> Void)?) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        super.init()
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false

        var views: [NSView] = []
        if let image {
            let iv = NSImageView(image: image)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.animates = true
            iv.wantsLayer = true
            iv.layer?.cornerRadius = 8
            iv.layer?.masksToBounds = true
            iv.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            iv.translatesAutoresizingMaskIntoConstraints = false
            let ratio = image.size.width > 0 ? image.size.height / image.size.width : 0.6
            iv.heightAnchor.constraint(equalToConstant: min(180, max(80, 296 * ratio))).isActive = true
            iv.widthAnchor.constraint(equalToConstant: 296).isActive = true
            views.append(iv)
        }
        let t = NSTextField(wrappingLabelWithString: title)
        t.font = .systemFont(ofSize: 13, weight: .semibold)
        t.textColor = tint ?? Theme.text
        t.preferredMaxLayoutWidth = 296
        t.maximumNumberOfLines = 3
        views.append(t)
        if let subtitle, !subtitle.isEmpty {
            let s = NSTextField(wrappingLabelWithString: subtitle)
            s.font = .systemFont(ofSize: 12)
            s.textColor = Theme.text2
            s.preferredMaxLayoutWidth = 296
            s.maximumNumberOfLines = 4
            s.lineBreakMode = .byTruncatingTail
            subtitleLabel = s
            views.append(s)
        }
        var row: [NSView] = []
        for b in buttons {
            row.append(Pill(b.title, style: b.primary ? .primary : .secondary, size: .small) { [weak self] in
                b.action()
                self?.close()
            })
        }
        let closeBtn = Pill("", style: .plain, symbol: "xmark", size: .small) { [weak self] in self?.close() }
        closeBtn.setAccessibilityLabel("Dismiss")
        row.append(NSView())
        row.append(closeBtn)
        let buttonRow = NSStackView(views: row)
        buttonRow.spacing = 6
        views.append(buttonRow)

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = HoverView { [weak self] inside in
            self?.hovering = inside
        }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 320),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
        ])
        content.translatesAutoresizingMaskIntoConstraints = false
        let sheet = Sheet()
        sheet.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: sheet.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: sheet.trailingAnchor),
            content.topAnchor.constraint(equalTo: sheet.topAnchor),
            content.bottomAnchor.constraint(equalTo: sheet.bottomAnchor),
        ])
        Sheet.dress(panel, with: sheet)
        panel.setContentSize(sheet.fittingSize)
        if let onClick { content.onClick = { [weak self] in onClick(); self?.close() } }
    }

    /// For a card that shows progress.
    func update(subtitle: String) {
        guard let s = subtitleLabel, s.stringValue != subtitle else { return }
        s.stringValue = subtitle
        if let content = panel.contentView { panel.setContentSize(content.fittingSize) }
        Card.layout()
    }

    func dismiss(after seconds: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.hovering { self.dismiss(after: 2) } else { self.close() }
        }
    }

    func close() {
        timer?.invalidate()
        panel.orderOut(nil)
        Card.cards.removeAll { $0 === self }
        Card.layout()
    }

    private static func layout() {
        guard let screen = NSScreen.main else { return }
        var y = screen.visibleFrame.minY + 16
        for c in cards.reversed() {
            let size = c.panel.frame.size
            c.panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - size.width - 16, y: y))
            y += size.height + 10
        }
    }
}

/// A short note at the bottom of the screen with a way to take back what just happened.
final class Toast {
    private static var current: Toast?
    let panel: NSPanel
    private var timer: Timer?

    static func show(_ text: String, undo: @escaping () -> Void) {
        current?.close()
        let t = Toast(text, undo: undo)
        current = t
        let mouse = NSEvent.mouseLocation
        let vis = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame ?? .zero
        let size = t.panel.frame.size
        t.panel.setFrameOrigin(NSPoint(x: vis.midX - size.width / 2, y: vis.minY + 32))
        t.panel.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text])
        t.closeSoon(after: 6)
    }

    fileprivate init(_ text: String, undo: @escaping () -> Void) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        let button = Pill("Undo", style: .secondary, size: .small) { [weak self] in
            self?.close()
            undo()
        }
        let row = NSStackView(views: [label(text, size: 13, weight: .medium), button])
        row.spacing = 16
        row.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 11)
        row.translatesAutoresizingMaskIntoConstraints = false
        let bar = Box(fill: Theme.dynamic(0x17181A, 0x17181A), stroke: Theme.dynamic(0x2E3138, 0x2E3138), radius: 24)
        let content = HoverView { [weak self] inside in
            if inside { self?.timer?.invalidate() } else { self?.closeSoon(after: 3) }
        }
        for (child, parent) in [(row as NSView, content as NSView), (content, bar)] {
            child.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: parent.leadingAnchor), child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
                child.topAnchor.constraint(equalTo: parent.topAnchor), child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            ])
        }
        bar.heightAnchor.constraint(equalToConstant: 48).isActive = true
        panel.contentView = bar
        panel.setContentSize(bar.fittingSize)
    }

    private func closeSoon(after seconds: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.close() }
    }

    func close() {
        timer?.invalidate()
        panel.orderOut(nil)
        if Toast.current === self { Toast.current = nil }
    }

    /// For TWEAK_PREVIEW.
    static func renderPreview(to folder: String) {
        if let v = Toast("Moved to History", undo: {}).panel.contentView {
            renderPNG(v, appearance: NSAppearance(named: .darkAqua), to: URL(fileURLWithPath: folder).appendingPathComponent("toast.png"))
        }
    }
}

final class ActionButton: NSButton {
    private var handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        controlSize = .small
        target = self
        action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
    /// These sit in panels that never activate Tweak: the first click has to count,
    /// even while another app is in front (Stop while recording, the buttons on a card).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class HoverView: NSView {
    var onHover: (Bool) -> Void
    var onClick: (() -> Void)?
    init(onHover: @escaping (Bool) -> Void) {
        self.onHover = onHover
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }
    override func mouseUp(with event: NSEvent) { onClick?() }
}
