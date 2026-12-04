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

/// A finished comment: the agent's summary or answer, and a box to ask a follow-up.
final class CommentWindow: NSObject, NSWindowDelegate {
    private static var open: [String: CommentWindow] = [:]
    let window: NSWindow
    private let id: String
    private let reply = NSTextField()
    private let onFollowUp: (Comment, String) -> Void

    static func show(_ c: Comment, onFollowUp: @escaping (Comment, String) -> Void) {
        open[c.id]?.window.close()
        let w = CommentWindow(c, onFollowUp: onFollowUp)
        open[c.id] = w
        NSApp.activate(ignoringOtherApps: true)
        w.window.makeKeyAndOrderFront(nil)
    }

    private init(_ c: Comment, onFollowUp: @escaping (Comment, String) -> Void) {
        id = c.id
        self.onFollowUp = onFollowUp
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 460), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = c.ask ? "Answer" : "Comment"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let head = NSTextField(wrappingLabelWithString: c.text)
        head.font = .systemFont(ofSize: 15, weight: .semibold)
        let meta = NSTextField(labelWithString: [c.target, c.app, c.project, CommentWindow.status(c)].compactMap { $0 }.joined(separator: " · "))
        meta.font = .systemFont(ofSize: 11)
        meta.textColor = .secondaryLabelColor
        meta.lineBreakMode = .byTruncatingTail

        let body = NSTextView()
        body.isEditable = false
        body.drawsBackground = false
        body.textContainerInset = NSSize(width: 4, height: 8)
        var text = c.answer ?? c.summary ?? c.progress ?? ""
        if let files = c.files, !files.isEmpty { text += "\n\nChanged: " + files.joined(separator: ", ") }
        if let md = try? NSAttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            let m = NSMutableAttributedString(attributedString: md)
            m.addAttribute(.font, value: NSFont.systemFont(ofSize: 13), range: NSRange(location: 0, length: m.length))
            m.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: m.length))
            body.textStorage?.setAttributedString(m)
        } else {
            body.string = text
            body.font = .systemFont(ofSize: 13)
        }
        let scroll = NSScrollView()
        scroll.documentView = body
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        body.autoresizingMask = [.width]
        body.isVerticallyResizable = true

        reply.placeholderString = "Ask a follow-up…"
        reply.target = self
        reply.action = #selector(followUp)
        let send = NSButton(title: "Ask", target: self, action: #selector(followUp))
        let row = NSStackView(views: [reply, send])

        var views: [NSView] = [head, meta, scroll, row]
        if let shot = c.screenshot, let img = NSImage(contentsOfFile: shot) {
            let iv = NSImageView(image: img)
            iv.imageScaling = .scaleProportionallyDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.heightAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true
            views.insert(iv, at: 2)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        for v in [head, meta, scroll, row] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            head.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
        ])
        window.contentView = content
    }

    static func status(_ c: Comment) -> String {
        switch c.status {
        case .working: return c.progress ?? "Working"
        case .done: return c.ask ? "Answered" : "Done"
        case .failed: return "Failed"
        }
    }

    @objc private func followUp() {
        let text = reply.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let c = Store.shared.comment(id) else { return }
        onFollowUp(c, text)
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        CommentWindow.open.removeValue(forKey: id)
    }
}
