import AppKit

/// The comment box that opens next to what you picked.
final class Composer: NSObject, NSTextViewDelegate {
    static var current: Composer?

    private enum Target: Equatable {
        case none
        case auto(name: String, folder: String, branch: String?, port: Int?)
        case folder(String)
    }

    let picked: Picked
    let image: CGImage?
    private var ask: Bool
    private let thread: [Turn]?
    private let send: (Composer, [String: Any], Comment) -> Void

    private var panel: KeyWindow!
    private let textView = FocusTextView()
    private let placeholder = NSTextField(labelWithString: "")
    private let prompt = label("", size: 12, weight: .semibold, color: Theme.text2)
    private let modeSwitch = ModeSwitch(["Edit", "Ask"])
    private let projectPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let hintText = NSTextField(wrappingLabelWithString: "")
    private let hintIcon = symbol("folder", size: 13, weight: .regular)
    private var hintActions: NSStackView!
    private var hint: NSView!
    private let sendButton = Pill("Send", style: .primary, shortcut: "↵")
    private var targets: [Target?] = []   // per popup item; nil = "Choose folder…"
    private var target: Target = .none

    init(picked: Picked, image: CGImage?, ask: Bool, thread: [Turn]? = nil, initialText: String = "",
         send: @escaping (Composer, [String: Any], Comment) -> Void) {
        self.picked = picked
        self.image = image
        self.ask = ask
        self.thread = thread
        self.send = send
        super.init()
        build(initialText: initialText)
    }

    static func open(picked: Picked, image: CGImage?, ask: Bool, thread: [Turn]? = nil, initialText: String = "", bridge: Bridge,
                     send: @escaping (Composer, [String: Any], Comment) -> Void) {
        current?.close()
        let c = Composer(picked: picked, image: image, ask: ask, thread: thread, initialText: initialText, send: send)
        current = c
        c.resolveProject(bridge: bridge)
        c.show()
    }

    // MARK: layout

    private static let width: CGFloat = 372

    private func build(initialText: String) {
        panel = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // Top strip: where the change goes, and a way out.
        projectPopup.target = self
        projectPopup.action = #selector(projectChanged)
        projectPopup.isBordered = false
        projectPopup.font = Theme.mono(11.5)
        projectPopup.contentTintColor = Theme.text
        projectPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectPopup.toolTip = "The project the agent works in"
        let closeButton = Pill("", style: .plain, symbol: "xmark", size: .small) { [weak self] in self?.close() }
        closeButton.setAccessibilityLabel("Close")
        let strip = NSStackView(views: [symbol("folder", size: 12, weight: .regular), projectPopup, NSView(), closeButton])
        strip.spacing = 6
        strip.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 8)

        // What you picked.
        let dot = Box(fill: Theme.accent, radius: 4)
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 8), dot.heightAnchor.constraint(equalToConstant: 8)])
        let targetLabel = label(picked.label, size: 13.5, weight: .semibold)
        targetLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var titleViews: [NSView] = [dot, targetLabel]
        if let src = picked.source {
            let s = label((src as NSString).lastPathComponent, size: 11, color: Theme.text2, mono: true)
            s.toolTip = src
            titleViews.append(s)
        }
        let titleRow = NSStackView(views: titleViews)
        titleRow.spacing = 8
        let where_ = label([picked.app, picked.url.map(Composer.shortURL)].compactMap { $0 }.joined(separator: " · "), size: 11.5, color: Theme.text2)
        where_.lineBreakMode = .byTruncatingMiddle
        let what = NSStackView(views: [titleRow, where_])
        what.orientation = .vertical
        what.alignment = .leading
        what.spacing = 3

        // The text.
        let field = Box(fill: Theme.surface, stroke: Theme.fieldLine, radius: 9)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 14)
        textView.textColor = Theme.text
        textView.insertionPointColor = Theme.accent
        textView.textContainerInset = NSSize(width: 6, height: 9)
        textView.delegate = self
        textView.string = initialText
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.drawsBackground = false
        textView.allowsUndo = true
        textView.onFocus = { [weak field] on in
            field?.stroke = on ? Theme.accent : Theme.fieldLine
            field?.strokeWidth = on ? 1.5 : 1
        }
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(scroll)
        placeholder.textColor = Theme.text3
        placeholder.font = .systemFont(ofSize: 14)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(placeholder)
        field.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: field.topAnchor, constant: 1),
            scroll.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -1),
            field.heightAnchor.constraint(equalToConstant: 92),
            placeholder.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 13),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: field.trailingAnchor, constant: -12),
            placeholder.topAnchor.constraint(equalTo: field.topAnchor, constant: 10),
        ])

        // What goes with it.
        var attachments: [NSView] = []
        if image != nil { attachments.append(Composer.check(picked.isArea ? "Screenshot of the area" : "Screenshot of the selection")) }
        if let c = picked.component {
            attachments.append(Composer.check(code: "<\(c)>", rest: picked.source.map { " in \(($0 as NSString).lastPathComponent)" } ?? ""))
        }
        if let sel = picked.selector {
            attachments.append(Composer.check(code: sel, rest: ""))
        } else {
            attachments.append(Composer.check("What macOS knows: role, label, text"))
        }
        if let t = thread, !t.isEmpty { attachments.append(Composer.check("The earlier answer")) }
        if picked.helperMissing {
            let add = Pill("Add the dev helper for components and source lines", style: .plain, symbol: "plus.circle", size: .small) { [weak self] in
                self?.askForHelper()
            }
            add.toolTip = PageHelper.scriptTag
            attachments.append(add)
        }
        let attach = NSStackView(views: attachments)
        attach.orientation = .vertical
        attach.alignment = .leading
        attach.spacing = 5

        hint = buildHint()

        // Bottom row.
        modeSwitch.selected = ask ? 1 : 0
        modeSwitch.onChange = { [weak self] i in
            self?.modeChosen = true
            self?.ask = i == 1
            self?.updateState()
        }
        modeSwitch.toolTip = "Edit changes code · Ask just answers  (⇥ switches)"
        sendButton.onClick = { [weak self] in self?.submit() }
        let bottom = NSStackView(views: [modeSwitch, NSView(), sendButton])
        bottom.spacing = 8

        let body = NSStackView(views: [what, prompt, field, attach, hint, bottom])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 12
        body.setCustomSpacing(8, after: prompt)
        body.setCustomSpacing(16, after: what)
        body.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        for v: NSView in [field, hint, bottom] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -32).isActive = true
        }
        what.translatesAutoresizingMaskIntoConstraints = false
        what.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -32).isActive = true

        let rule = Rule()
        let stack = NSStackView(views: [strip, rule, body])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v: NSView in [strip, rule, body] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let sheet = Sheet()
        sheet.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: sheet.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: sheet.trailingAnchor),
            stack.topAnchor.constraint(equalTo: sheet.topAnchor),
            stack.bottomAnchor.constraint(equalTo: sheet.bottomAnchor),
            sheet.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        Sheet.dress(panel, with: sheet)
        fillProjects(auto: nil)
        updateState()
    }

    /// A quiet note with what to do about it, instead of a warning in orange.
    private func buildHint() -> NSView {
        hintText.font = .systemFont(ofSize: 12)
        hintText.textColor = Theme.text
        hintText.preferredMaxLayoutWidth = 290
        let choose = Pill("Choose folder…", style: .secondary, size: .small) { [weak self] in self?.chooseFolder() }
        let askInstead = Pill("Ask instead", style: .plain, size: .small) { [weak self] in
            guard let self else { return }
            self.setMode(ask: true)
        }
        hintActions = NSStackView(views: [choose, askInstead, NSView()])
        hintActions.spacing = 4
        let text = NSStackView(views: [hintText, hintActions])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 8
        let row = NSStackView(views: [hintIcon, text])
        row.alignment = .top
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        let box = Box(fill: Theme.surfaceAlt, radius: 9)
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            row.topAnchor.constraint(equalTo: box.topAnchor),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func showHint(_ name: String, _ text: String, actions: Bool) {
        hintIcon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        hintText.stringValue = text
        hintActions.isHidden = !actions
        hint.isHidden = false
    }

    private static func check(_ text: String) -> NSView { check(code: nil, rest: text) }

    private static func check(code: String?, rest: String) -> NSView {
        var views: [NSView] = [symbol("checkmark", size: 10, weight: .bold, color: Theme.ok)]
        if let code {
            let c = label(code, size: 11.5, color: Theme.text, mono: true)
            c.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            views.append(c)
        }
        if !rest.isEmpty { views.append(label(rest, size: 12, color: Theme.text2)) }
        let s = NSStackView(views: views)
        s.spacing = code == nil ? 8 : 6
        s.setHuggingPriority(.defaultHigh, for: .horizontal)
        return s
    }

    static func shortURL(_ s: String) -> String {
        guard let u = URL(string: s), let host = u.host else { return s }
        return host + (u.port.map { ":\($0)" } ?? "") + (u.path == "/" ? "" : u.path)
    }

    private func show() {
        panel.layoutIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 380, height: 300)
        let f = Geometry.cocoa(picked.frame)
        let screen = NSScreen.screens.first { $0.frame.intersects(f) } ?? NSScreen.main!
        let vis = screen.visibleFrame
        var origin = NSPoint(x: f.maxX + 16, y: f.maxY - size.height)
        if origin.x + size.width > vis.maxX { origin.x = f.minX - size.width - 16 }
        if origin.x < vis.minX || f.width > vis.width * 0.6 {
            origin.x = min(max(f.midX - size.width / 2, vis.minX + 16), vis.maxX - size.width - 16)
            origin.y = f.minY - size.height - 16
            if origin.y < vis.minY { origin.y = vis.minY + 40 }
        }
        origin.y = min(max(origin.y, vis.minY + 16), vis.maxY - size.height - 16)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
    }

    // MARK: project

    private func resolveProject(bridge: Bridge) {
        guard let url = picked.url, let u = URL(string: url), let host = u.host,
              ["localhost", "127.0.0.1", "0.0.0.0", "[::1]", "::1"].contains(host) else { return }
        bridge.send(["type": "resolveProject", "url": url]) { [weak self] reply in
            guard let self, let p = reply["project"] as? [String: Any], let folder = p["folder"] as? String else { return }
            self.fillProjects(auto: .auto(name: p["name"] as? String ?? folder, folder: folder, branch: p["branch"] as? String, port: p["port"] as? Int))
        }
    }

    private func fillProjects(auto: Target?) {
        projectPopup.removeAllItems()
        targets = []
        let home = NSHomeDirectory()
        let short = { (s: String) in s.hasPrefix(home) ? "~" + s.dropFirst(home.count) : s }
        if case .auto(let name, let folder, let branch, let port)? = auto {
            projectPopup.addItem(withTitle: "\(name)\(branch.map { " · \($0)" } ?? "")")
            projectPopup.lastItem?.toolTip = "\(short(folder))\(port.map { ", serving :\($0)" } ?? "")"
            targets.append(auto)
        }
        projectPopup.addItem(withTitle: "No project")
        targets.append(Target.none)
        for f in Store.shared.projectFolders {
            projectPopup.addItem(withTitle: short(f))
            targets.append(.folder(f))
        }
        projectPopup.menu?.addItem(.separator())
        targets.append(Target.none)
        projectPopup.addItem(withTitle: "Choose folder…")
        targets.append(nil)

        // Default: the localhost project, else the folder this app used last time.
        if let auto {
            target = auto
            projectPopup.selectItem(at: 0)
        } else if let saved = Store.shared.project(forApp: picked.bundleId), !saved.isEmpty,
                  let i = targets.firstIndex(where: { $0 == .folder(saved) }) {
            target = .folder(saved)
            projectPopup.selectItem(at: i)
        } else {
            target = .none
            projectPopup.selectItem(at: auto == nil ? 0 : 1)
        }
        matchModeToProject()
        updateState()
    }

    /// Without a project there is nothing to edit, so the box switches to Ask. It goes
    /// back to Edit when a project turns up (the localhost lookup answers, or you pick a
    /// folder), unless you chose the mode yourself.
    private var modeChosen = false
    private var autoAsk = false
    private func matchModeToProject() {
        if target == .none, !ask, !modeChosen {
            ask = true
            autoAsk = true
            modeSwitch.selected = 1
        } else if target != .none, ask, autoAsk {
            ask = false
            autoAsk = false
            modeSwitch.selected = 0
        }
    }

    @objc private func projectChanged() {
        let i = projectPopup.indexOfSelectedItem
        guard i >= 0, i < targets.count else { return }
        if let t = targets[i] {
            target = t
            switch t {
            case .folder(let f): Store.shared.setProject(f, forApp: picked.bundleId)
            case .none: Store.shared.setProject("", forApp: picked.bundleId)
            case .auto: break
            }
            modeChosen = false   // picking "No project" means Ask; picking a folder means Edit again
            matchModeToProject()
            updateState()
            return
        }
        chooseFolder()
    }

    private func chooseFolder() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.message = "Pick the project folder the agent should work in"
        open.level = .modalPanel
        if open.runModal() == .OK, let url = open.url {
            Store.shared.rememberProject(url.path)
            Store.shared.setProject(url.path, forApp: picked.bundleId)
            let keepAuto = targets.first { if case .auto = $0 { return true } else { return false } } ?? nil
            fillProjects(auto: keepAuto)
            if let idx = targets.firstIndex(where: { $0 == .folder(url.path) }) {
                projectPopup.selectItem(at: idx)
                target = .folder(url.path)
            }
        } else {
            fillProjects(auto: targets.first { if case .auto = $0 { return true } else { return false } } ?? nil)
        }
        matchModeToProject()
        updateState()
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: state

    private func setMode(ask: Bool) {
        self.ask = ask
        modeSwitch.selected = ask ? 1 : 0
        updateState()
    }

    private func updateState() {
        prompt.stringValue = ask ? "What do you want to know?" : "What should change?"
        placeholder.stringValue = ask ? "Ask anything, or just press ↵ for “\(Comment.defaultQuestion)”" : "Make this a primary button…"
        placeholder.isHidden = !textView.string.isEmpty
        let noProject = target == .none
        if !ask && noProject {
            showHint("folder", "To make a change, the agent needs the project's folder.", actions: true)
        } else if ask && noProject && picked.url == nil {
            showHint("text.bubble", "No project picked, so the agent answers from the picture and what macOS reports.", actions: false)
        } else {
            hint.isHidden = true
        }
        // An empty question is fine; an empty change isn't.
        let empty = textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendButton.isEnabled = ask || !(empty || noProject)
        panel?.layoutIfNeeded()
    }

    func textDidChange(_ notification: Notification) { updateState() }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if NSEvent.modifierFlags.contains(.shift) { return false }
            if sendButton.isEnabled { submit() }
            return true
        }
        if selector == #selector(NSResponder.insertTab(_:)) {
            modeChosen = true
            autoAsk = false
            setMode(ask: !ask)
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        return false
    }

    /// Turns this comment into the request to add the dev helper to the app.
    private func askForHelper() {
        textView.string = PageHelper.installRequest
        modeChosen = true
        autoAsk = false
        setMode(ask: false)
        panel.makeFirstResponder(textView)
    }

    @objc func close() {
        panel.orderOut(nil)
        if Composer.current === self { Composer.current = nil }
    }

    private func submit() {
        guard sendButton.isEnabled else { return }
        let typed = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = typed.isEmpty ? Comment.defaultQuestion : typed
        let id = "mac-" + UUID().uuidString.prefix(8).lowercased()
        let shot = image.flatMap { Capture.saveForAgent($0, id: id) }

        var c: [String: Any] = [
            "id": id, "mode": ask ? "ask" : "edit", "text": text, "source": "mac",
            "app": picked.app, "window": picked.window, "url": picked.url ?? "",
            "html": picked.details, "selector": picked.selector ?? "",
        ]
        if let shot { c["screenshot"] = shot.path }
        if picked.isArea { c["area"] = true }
        if let thread { c["thread"] = thread.map { ["role": $0.role, "text": $0.text] } }

        var msg: [String: Any] = ["type": "sendBatch", "url": picked.url ?? "", "comments": [c]]
        var projectName: String?
        var folder: String?
        switch target {
        case .none: msg["noProject"] = true
        case .folder(let f): msg["folder"] = f; folder = f; projectName = (f as NSString).lastPathComponent
        case .auto(let name, let f, _, _): folder = f; projectName = name
        }
        let comment = Comment(id: id, text: text, ask: ask, status: .working, progress: "Sending…", app: picked.app, target: picked.label,
                              url: picked.url, project: projectName, folder: folder, screenshot: shot?.path, thread: thread, created: Date(), conversation: id, anchor: picked.spot?.anchor)
        send(self, msg, comment)
        close()
    }
}

// MARK: previews

extension Composer {
    /// `TWEAK_PREVIEW=<folder> Tweak` draws the comment box in a few states, light and dark,
    /// to PNGs there and quits. For checking the design without pointing at anything.
    static func renderPreviews(to folder: String) {
        let base = Picked(element: nil, frame: .zero, app: "Arc", bundleId: nil, window: "", url: "http://localhost:4321/pricing",
                          label: "button “Pay invoice”", details: "", selector: "#root > footer > button.pay")
        var withHelper = base
        withHelper.component = "PayButton"
        withHelper.source = "src/InvoiceFooter.tsx:41"
        var noHelper = base
        noHelper.label = "group"
        noHelper.selector = "#code.lk-code"
        noHelper.helperMissing = true
        let cases: [(String, Picked, Bool, String)] = [
            ("edit", withHelper, false, "Wire this to POST /api/pay and show a spinner while it runs."),
            ("ask", noHelper, true, ""),
            ("noproject", noHelper, false, ""),
        ]
        for (name, picked, ask, text) in cases {
            for dark in [false, true] {
                let c = Composer(picked: picked, image: nil, ask: ask, initialText: text) { _, _, _ in }
                if name == "edit" { c.fillProjects(auto: .auto(name: "acme", folder: "~/dev/acme", branch: "main", port: 3000)) }
                c.panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                guard let view = c.panel.contentView else { continue }
                view.appearance = c.panel.appearance
                view.layoutSubtreeIfNeeded()
                view.setFrameSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let scale: CGFloat = 2
                let size = view.bounds.size
                guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                ctx.scaleBy(x: scale, y: scale)
                view.appearance!.performAsCurrentDrawingAppearance {
                    view.layer?.render(in: ctx)   // boxes, borders
                    // ...then text, icons and controls, which draw rather than live in layers.
                    if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        if let cg = rep.cgImage { ctx.draw(cg, in: CGRect(origin: .zero, size: size)) }
                    }
                }
                if let img = ctx.makeImage() {
                    let url = URL(fileURLWithPath: folder).appendingPathComponent("composer-\(name)-\(dark ? "dark" : "light").png")
                    let rep = NSBitmapImageRep(cgImage: img)
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                }
            }
        }
    }
}
