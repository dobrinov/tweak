import AppKit

/// A conversation: what you asked, what Claude said, and a box to ask more. It opens next
/// to its marker and stays current while Claude works. Closing the window only puts it
/// away; "Done" takes the marker off the screen and moves it to History.
final class ConversationWindow: NSObject, NSWindowDelegate {
    private static var open: [String: ConversationWindow] = [:]
    static var onFollowUp: ((Comment, String) -> Void)?
    static var onStop: ((Comment) -> Void)?
    static var onClose: ((String) -> Void)?
    static var onReopen: ((String) -> Void)?

    private final class Window: NSWindow {
        override func cancelOperation(_ sender: Any?) { close() }
    }

    let window: NSWindow
    private let id: String      // the conversation's
    private let meta = label("", size: 11.5, color: Theme.text2)
    private let picture = NSImageView()
    // TextKit 1: code blocks are drawn as text tables, which TextKit 2 doesn't do.
    private let body = NSTextView(usingTextLayoutManager: false)
    private let reply = NSTextField()
    private var askButton: Pill!
    private var stopButton: Pill!
    private var closeButton: Pill!
    private var shown: String?
    private var shownPicture: String?

    /// Opens the conversation next to `pin`, or in the middle of the screen.
    static func show(_ c: Comment, near pin: NSRect? = nil) {
        let id = c.conversationId
        let w = open[id] ?? ConversationWindow(c)
        if open[id] == nil {
            open[id] = w
            if let pin { w.place(near: pin) } else { w.window.center() }
        }
        NSApp.activate(ignoringOtherApps: true)
        w.window.makeKeyAndOrderFront(nil)
        if c.status != .working { w.window.makeFirstResponder(w.reply) }
        Store.shared.markSeen(id)
    }

    /// Clicking a marker again puts its conversation away.
    static func toggle(_ c: Comment, near pin: NSRect?) {
        if let w = open[c.conversationId]?.window, w.isKeyWindow { w.close() } else { show(c, near: pin) }
    }

    static func isShowing(_ conversation: String) -> Bool { open[conversation]?.window.isVisible == true }
    static func close(_ conversation: String) { open[conversation]?.window.close() }

    static func refresh() {
        for (id, w) in open { if let c = Store.shared.conversation(id) { w.update(c) } }
    }

    private init(_ c: Comment) {
        id = c.conversationId
        window = Window(contentRect: NSRect(x: 0, y: 0, width: 460, height: 480), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Conversation"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 380, height: 300)

        body.isEditable = false
        body.isSelectable = true
        body.drawsBackground = false
        body.textContainerInset = NSSize(width: 0, height: 4)
        body.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        body.autoresizingMask = [.width]
        body.isVerticallyResizable = true
        let scroll = NSScrollView()
        scroll.documentView = body
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        picture.imageScaling = .scaleProportionallyDown
        picture.imageAlignment = .alignLeft
        picture.heightAnchor.constraint(lessThanOrEqualToConstant: 90).isActive = true
        picture.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picture.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        reply.target = self
        reply.action = #selector(followUp)
        reply.font = .systemFont(ofSize: 13)
        reply.controlSize = .large
        reply.bezelStyle = .roundedBezel
        askButton = Pill("Ask", style: .primary, shortcut: "↵") { [weak self] in self?.followUp() }
        let replyRow = NSStackView(views: [reply, askButton])
        replyRow.spacing = 8

        closeButton = Pill("Done", style: .secondary, symbol: "checkmark", size: .small) { [weak self] in self?.closeOrReopen() }
        stopButton = Pill("Stop", style: .plain, symbol: "stop.fill", size: .small) { [weak self] in
            guard let self, let c = Store.shared.conversation(self.id) else { return }
            Self.onStop?(c)
        }
        let bottom = NSStackView(views: [closeButton, NSView(), stopButton])

        let stack = NSStackView(views: [meta, picture, scroll, replyRow, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = Box(fill: Theme.surface)
        content.addSubview(stack)
        for v: NSView in [meta, picture, scroll, replyRow, bottom] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])
        window.contentView = content
        window.setContentSize(NSSize(width: 460, height: 480))
        update(c)
    }

    private func place(near pin: NSRect) {
        let size = window.frame.size
        let vis = (NSScreen.screens.first { $0.frame.intersects(pin) } ?? NSScreen.main)?.visibleFrame ?? .zero
        var x = pin.maxX + 10
        if x + size.width > vis.maxX - 8 { x = pin.minX - size.width - 10 }
        x = min(max(x, vis.minX + 8), vis.maxX - size.width - 8)
        let y = min(max(pin.maxY - size.height, vis.minY + 8), vis.maxY - size.height - 8)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: content

    static func status(_ c: Comment) -> String {
        switch c.status {
        case .working: return c.progress ?? "Working"
        case .done: return c.ask ? "Answered" : "Done"
        case .failed: return "Failed"
        }
    }

    private func update(_ c: Comment) {
        meta.stringValue = [c.closed == nil ? nil : "Closed", c.target, c.app, c.project].compactMap { $0 }.joined(separator: " · ")
        if c.screenshot != shownPicture || shown == nil {
            shownPicture = c.screenshot
            picture.image = c.screenshot.flatMap { NSImage(contentsOfFile: $0) }
            picture.isHidden = picture.image == nil
        }
        let working = c.status == .working
        stopButton.isHidden = !working
        reply.isEnabled = !working
        reply.placeholderString = working ? "Claude is working…" : "Ask a follow-up…"
        askButton.isEnabled = !working
        closeButton.title = c.closed == nil ? "Done" : "Reopen"
        closeButton.toolTip = c.closed == nil ? "Takes its marker off the screen. It stays in Tweak's menu, under History." : "Puts its marker back on the screen"

        let state = [c.id, c.status.rawValue, c.progress, c.summary, c.answer].map { $0 ?? "" }.joined(separator: "\u{1}")
        guard state != shown else { return }
        shown = state
        let (text, latest) = Self.transcript(c)
        body.textStorage?.setAttributedString(text)
        // Start at the latest question; what came before is above it.
        if let lm = body.layoutManager, let tc = body.textContainer {
            lm.ensureLayout(for: tc)
            let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: latest, length: 1), actualCharacterRange: nil)
            body.scroll(NSPoint(x: 0, y: latest == 0 ? 0 : lm.boundingRect(forGlyphRange: glyphs, in: tc).minY))
        }
        if window.isVisible, window.isKeyWindow, !working {
            let id = id
            DispatchQueue.main.async { Store.shared.markSeen(id) }
        }
    }

    /// Every turn, oldest first, and where the latest question starts.
    static func transcript(_ c: Comment) -> (NSAttributedString, Int) {
        let out = NSMutableAttributedString()
        func who(_ name: String, _ color: NSColor) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = out.length > 0 ? 8 : 0
            p.paragraphSpacing = 3
            out.append(NSAttributedString(string: name + "\n", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color, .paragraphStyle: p]))
        }
        func you(_ text: String) {
            who("You", Theme.text2)
            out.append(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13.5, weight: .semibold), .foregroundColor: Theme.text]))
        }
        for t in c.thread ?? [] {
            if t.role == "agent" { who("Claude", Theme.accent); out.append(trimmed(Markdown.render(t.text))) } else { you(t.text) }
        }
        let latest = out.length
        you(c.text)
        switch c.status {
        case .working:
            who("Claude", Theme.accent)
            out.append(NSAttributedString(string: c.progress ?? "Working…", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.text2]))
        case .failed:
            who("Didn't work", .systemRed)
            out.append(trimmed(Markdown.render(c.summary ?? "No reason given.")))
        case .done:
            who("Claude", Theme.accent)
            var text = c.answer ?? c.summary ?? ""
            if let files = c.files, !files.isEmpty { text += "\n\n**Changed**\n" + files.map { "- `\($0)`" }.joined(separator: "\n") }
            out.append(trimmed(Markdown.render(text)))
        }
        return (out, latest)
    }

    private static func trimmed(_ s: NSAttributedString) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: s)
        while m.string.hasSuffix("\n") { m.deleteCharacters(in: NSRange(location: m.length - 1, length: 1)) }
        return m
    }

    // MARK: actions

    @objc private func followUp() {
        let text = reply.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let c = Store.shared.conversation(id), c.status != .working else { return }
        reply.stringValue = ""
        Self.onFollowUp?(c, text)
    }

    private func closeOrReopen() {
        guard let c = Store.shared.conversation(id) else { return }
        if c.closed == nil { Self.onClose?(id) } else { Self.onReopen?(id) }
    }

    func windowDidBecomeKey(_ notification: Notification) { Store.shared.markSeen(id) }

    func windowWillClose(_ notification: Notification) { Self.open.removeValue(forKey: id) }
}

extension ConversationWindow {
    /// For TWEAK_PREVIEW: the window and the markers, in each state.
    static func renderPreviews(to folder: String) {
        let url = { (n: String) in URL(fileURLWithPath: folder).appendingPathComponent(n + ".png") }
        var c = Comment(id: "p", text: "And on mobile?", ask: true, status: .done, app: "Arc", target: "button “Pay invoice”", project: "acme", created: Date())
        c.thread = [Turn(role: "user", text: "Which component renders this?"), Turn(role: "agent", text: "`PayButton`, in **src/InvoiceFooter.tsx**.")]
        c.answer = "The same one. Below 640 px the footer stacks, so the button fills the width:\n\n```css\n.footer { flex-direction: column; }\n```\n\n- It keeps its label\n- The total moves above it"
        var working = c
        working.status = .working
        working.progress = "Reading InvoiceFooter.tsx"
        var failed = c
        failed.status = .failed
        failed.summary = "I couldn't find that button in this project."
        var edited = c
        edited.ask = false
        for (name, c) in [("answered", c), ("working", working), ("failed", failed), ("edited", edited)] {
            for dark in [false, true] {
                let look = NSAppearance(named: dark ? .darkAqua : .aqua)
                let w = ConversationWindow(c)
                w.window.appearance = look
                if name != "edited", let v = w.window.contentView {
                    v.widthAnchor.constraint(equalToConstant: 460).isActive = true
                    v.heightAnchor.constraint(equalToConstant: 480).isActive = true
                    renderPNG(v, appearance: look, to: url("conversation-\(name)-\(dark ? "dark" : "light")"))
                }
            }
        }
        var steps = ["Sending…", "Starting", "Reading Nav.tsx", "Editing Nav.tsx"].map { step in
            var c = working
            c.progress = step
            return c
        }
        steps += [edited, failed]
        var read = edited
        read.seen = true
        steps.append(read)
        let side = Pin.size + Pin.margin * 2
        for (i, c) in steps.enumerated() {
            let pin = PinView(frame: NSRect(x: 0, y: 0, width: side, height: side))
            pin.translatesAutoresizingMaskIntoConstraints = false
            pin.widthAnchor.constraint(equalToConstant: side).isActive = true
            pin.heightAnchor.constraint(equalToConstant: side).isActive = true
            pin.show(c)
            renderPNG(pin, appearance: NSAppearance(named: .aqua), to: url("pin-\(i)-\(Figure(c).rawValue)"), scale: 4)
        }
    }
}
