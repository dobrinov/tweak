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
    private let textView = NSTextView()
    private let placeholder = NSTextField(labelWithString: "")
    private let modeControl = NSSegmentedControl(labels: ["Edit", "Ask"], trackingMode: .selectOne, target: nil, action: nil)
    private let projectPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let warning = NSTextField(labelWithString: "")
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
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

    private func build(initialText: String) {
        panel = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let targetLabel = NSTextField(labelWithString: picked.label)
        targetLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        targetLabel.textColor = Theme.accent
        targetLabel.lineBreakMode = .byTruncatingTail
        let where_ = NSTextField(labelWithString: [picked.app, picked.url.map(Composer.shortURL)].compactMap { $0 }.joined(separator: " · "))
        where_.font = .systemFont(ofSize: 11)
        where_.textColor = .secondaryLabelColor
        where_.lineBreakMode = .byTruncatingMiddle

        projectPopup.target = self
        projectPopup.action = #selector(projectChanged)
        projectPopup.controlSize = .small
        projectPopup.font = .systemFont(ofSize: 11)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.delegate = self
        textView.string = initialText
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.drawsBackground = false
        textView.allowsUndo = true
        scroll.documentView = textView
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 96).isActive = true

        placeholder.textColor = .placeholderTextColor
        placeholder.font = .systemFont(ofSize: 14)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 11),
            placeholder.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 8),
        ])

        var attachments: [NSView] = []
        if image != nil { attachments.append(Composer.check(picked.isArea ? "Screenshot of the area" : "Screenshot of the selection")) }
        if let c = picked.component {
            attachments.append(Composer.check("<\(c)>\(picked.source.map { " in \($0)" } ?? "")"))
        }
        attachments.append(Composer.check(picked.selector.map { "\($0) · \(picked.app)" } ?? "What macOS knows about it: role, label, text"))
        if picked.helperMissing {
            let add = ActionButton(title: "Add Tweak's dev helper for component and source line…") { [weak self] in self?.askForHelper() }
            add.isBordered = false
            add.contentTintColor = Theme.accent
            add.font = .systemFont(ofSize: 11, weight: .medium)
            add.toolTip = PageHelper.scriptTag
            attachments.append(add)
        }
        if let t = thread, !t.isEmpty { attachments.append(Composer.check("The earlier answer")) }

        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.selectedSegment = ask ? 1 : 0

        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemOrange
        warning.lineBreakMode = .byWordWrapping
        warning.maximumNumberOfLines = 2
        warning.preferredMaxLayoutWidth = 340

        sendButton.target = self
        sendButton.action = #selector(submit)
        sendButton.bezelColor = Theme.accent
        sendButton.keyEquivalent = "\r"
        sendButton.keyEquivalentModifierMask = [.command]
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close))
        cancel.keyEquivalent = "\u{1b}"

        let bottom = NSStackView(views: [modeControl, NSView(), cancel, sendButton])
        bottom.distribution = .fill
        bottom.spacing = 8

        let header = NSStackView(views: [targetLabel, NSView(), projectPopup])
        header.spacing = 8
        targetLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let attach = NSStackView(views: attachments)
        attach.orientation = .vertical
        attach.alignment = .leading
        attach.spacing = 4

        let stack = NSStackView(views: [header, where_, scroll, attach, warning, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 30, left: 16, bottom: 16, right: 16)
        for v in [header, scroll, bottom, where_] { v.translatesAutoresizingMaskIntoConstraints = false }
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 380),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            where_.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
        panel.contentView = content
        fillProjects(auto: nil)
        updateState()
    }

    private static func check(_ text: String) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .systemGreen
        icon.symbolConfiguration = .init(pointSize: 10, weight: .bold)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        let s = NSStackView(views: [icon, label])
        s.spacing = 6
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
        projectPopup.addItem(withTitle: "No project (Ask only)")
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
        updateState()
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
            updateState()
            return
        }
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
        updateState()
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: state

    @objc private func modeChanged() {
        ask = modeControl.selectedSegment == 1
        updateState()
    }

    private func updateState() {
        placeholder.stringValue = ask ? "Ask about it: which component is this? where does this come from?" : "What should change?"
        placeholder.isHidden = !textView.string.isEmpty
        let noProject = target == .none
        if !ask && noProject {
            warning.stringValue = "Edit needs a project to change. Pick its folder above, or switch to Ask."
            warning.isHidden = false
        } else if ask && noProject && picked.url == nil {
            warning.stringValue = "No project: the agent answers from the screenshot and what macOS reports."
            warning.isHidden = false
        } else {
            warning.isHidden = true
        }
        sendButton.isEnabled = !textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !(noProject && !ask)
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
            ask.toggle()
            modeControl.selectedSegment = ask ? 1 : 0
            updateState()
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
        ask = false
        modeControl.selectedSegment = 0
        updateState()
        panel.makeFirstResponder(textView)
    }

    @objc func close() {
        panel.orderOut(nil)
        if Composer.current === self { Composer.current = nil }
    }

    @objc private func submit() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, sendButton.isEnabled else { return }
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
                              url: picked.url, project: projectName, folder: folder, screenshot: shot?.path, thread: thread, created: Date())
        send(self, msg, comment)
        close()
    }
}
