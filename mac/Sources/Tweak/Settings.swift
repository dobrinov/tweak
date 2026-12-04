import AppKit
import ServiceManagement

final class SettingsWindow: NSObject, NSWindowDelegate {
    static var shared: SettingsWindow?

    let window: NSWindow
    private var recorders: [ShortcutButton] = []
    private let axStatus = NSTextField(labelWithString: "")
    private let screenStatus = NSTextField(labelWithString: "")
    private let agentStatus = NSTextField(labelWithString: "")
    private var refresh: Timer?
    private let bridge: Bridge

    static func show(bridge: Bridge) {
        if shared == nil { shared = SettingsWindow(bridge: bridge) }
        NSApp.activate(ignoringOtherApps: true)
        shared?.update()
        shared?.window.makeKeyAndOrderFront(nil)
    }

    private init(bridge: Bridge) {
        self.bridge = bridge
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Tweak Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self

        var rows: [NSView] = [section("Shortcuts", "They work in every app, even when Tweak isn't in front. Click one and press new keys; ⌫ clears it.")]
        for action in Action.allCases {
            let b = ShortcutButton(action: action)
            recorders.append(b)
            rows.append(row(action.title, action.detail, b))
        }

        rows.append(section("Saving", nil))
        let folder = NSPopUpButton(frame: .zero, pullsDown: false)
        folder.addItems(withTitles: ["Desktop", "Downloads"])
        folder.selectItem(withTitle: UserDefaults.standard.string(forKey: "saveFolder") ?? "Desktop")
        folder.target = self
        folder.action = #selector(folderChanged(_:))
        rows.append(row("Save screenshots and GIFs to", nil, folder))

        let fps = NSPopUpButton(frame: .zero, pullsDown: false)
        fps.addItems(withTitles: ["10 fps", "15 fps", "20 fps", "30 fps"])
        fps.selectItem(withTitle: "\(UserDefaults.standard.integer(forKey: "gifFPS").nonZero ?? 15) fps")
        fps.target = self
        fps.action = #selector(fpsChanged(_:))
        let width = NSPopUpButton(frame: .zero, pullsDown: false)
        width.addItems(withTitles: ["640 px", "800 px", "1000 px", "1280 px", "1600 px"])
        width.selectItem(withTitle: "\(UserDefaults.standard.integer(forKey: "gifWidth").nonZero ?? 800) px")
        width.target = self
        width.action = #selector(widthChanged(_:))
        let gif = NSStackView(views: [fps, width])
        rows.append(row("GIFs", "Frame rate and largest width.", gif))
        let clicks = NSButton(checkboxWithTitle: "Show clicks and drags", target: self, action: #selector(showClicksChanged(_:)))
        clicks.state = Recorder.showClicks ? .on : .off
        let keys = NSButton(checkboxWithTitle: "Show keys pressed", target: self, action: #selector(showKeysChanged(_:)))
        keys.state = Recorder.showKeys ? .on : .off
        let show = NSStackView(views: [clicks, keys])
        show.orientation = .vertical
        show.alignment = .leading
        show.spacing = 4
        rows.append(row("In recordings", "Drawn into the GIF: a ring where you click, and the keys you press at the bottom.", show))

        let login = NSButton(checkboxWithTitle: "Start Tweak when you log in", target: self, action: #selector(loginChanged(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        rows.append(row("", nil, login))

        rows.append(section("Permissions", nil))
        let ax = NSButton(title: "Open", target: self, action: #selector(openAccessibility))
        rows.append(row("Accessibility", "To know what you point at. Without it you get a picture and no element.", NSStackView(views: [axStatus, ax])))
        let sc = NSButton(title: "Open", target: self, action: #selector(openScreenRecording))
        rows.append(row("Screen Recording", "For screenshots, GIFs and the picture attached to a comment.", NSStackView(views: [screenStatus, sc])))
        let log = NSButton(title: "Show log", target: self, action: #selector(openLog))
        rows.append(row("Agent", "Claude Code, run by the bridge inside Tweak.", NSStackView(views: [agentStatus, log])))

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 600),
        ])
        for r in rows { r.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true }
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        refresh = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.update() }
    }

    private func section(_ title: String, _ detail: String?) -> NSView {
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 15, weight: .bold)
        var views: [NSView] = [t]
        if let detail {
            let d = NSTextField(wrappingLabelWithString: detail)
            d.font = .systemFont(ofSize: 12)
            d.textColor = .secondaryLabelColor
            views.append(d)
        }
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 2
        s.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 2, right: 0)
        return s
    }

    private func row(_ title: String, _ detail: String?, _ control: NSView) -> NSView {
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 13, weight: .semibold)
        var left: [NSView] = [t]
        if let detail {
            let d = NSTextField(wrappingLabelWithString: detail)
            d.font = .systemFont(ofSize: 11)
            d.textColor = .secondaryLabelColor
            d.preferredMaxLayoutWidth = 330
            left.append(d)
        }
        let l = NSStackView(views: left)
        l.orientation = .vertical
        l.alignment = .leading
        l.spacing = 1
        l.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .horizontal)
        let r = NSStackView(views: [l, control])
        r.distribution = .fill
        r.alignment = .centerY
        return r
    }

    func update() {
        let ok = { (yes: Bool) in yes ? "✓ Allowed" : "Not allowed" }
        axStatus.stringValue = ok(Inspector.trusted)
        axStatus.textColor = Inspector.trusted ? .systemGreen : .systemOrange
        screenStatus.stringValue = ok(Capture.hasAccess)
        screenStatus.textColor = Capture.hasAccess ? .systemGreen : .systemOrange
        agentStatus.stringValue = bridge.connected ? "✓ Ready" : "Starting…"
        agentStatus.textColor = bridge.connected ? .systemGreen : .secondaryLabelColor
    }

    @objc private func folderChanged(_ p: NSPopUpButton) { UserDefaults.standard.set(p.titleOfSelectedItem, forKey: "saveFolder") }
    @objc private func fpsChanged(_ p: NSPopUpButton) { UserDefaults.standard.set(Int(p.titleOfSelectedItem?.split(separator: " ").first ?? "15"), forKey: "gifFPS") }
    @objc private func showClicksChanged(_ b: NSButton) { UserDefaults.standard.set(b.state == .on, forKey: "gifShowClicks") }
    @objc private func showKeysChanged(_ b: NSButton) { UserDefaults.standard.set(b.state == .on, forKey: "gifShowKeys") }
    @objc private func widthChanged(_ p: NSPopUpButton) { UserDefaults.standard.set(Int(p.titleOfSelectedItem?.split(separator: " ").first ?? "800"), forKey: "gifWidth") }

    @objc private func loginChanged(_ b: NSButton) {
        do {
            if b.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            b.state = SMAppService.mainApp.status == .enabled ? .on : .off
            NSLog("Tweak: login item: \(error)")
        }
    }

    @objc private func openAccessibility() {
        Inspector.promptForAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openScreenRecording() {
        Capture.requestAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Paths.logs.appendingPathComponent("bridge.log"))
    }

    func windowWillClose(_ notification: Notification) {
        for r in recorders { r.cancel() }
    }
}

/// Click, then press the new keys.
final class ShortcutButton: NSButton {
    let shortcutAction: Action
    private var monitor: Any?

    init(action: Action) {
        shortcutAction = action
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        self.action = #selector(begin)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        show()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func show() {
        title = Hotkeys.shared.shortcut(for: shortcutAction)?.display ?? "Not set"
    }

    @objc private func begin() {
        if monitor != nil { cancel(); return }
        title = "Press keys…"
        Hotkeys.shared.pause()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            switch Int(e.keyCode) {
            case 53: self.cancel()                                  // esc
            case 51, 117: self.finish(nil)                           // delete clears
            default:
                if let s = Shortcut.from(event: e) { self.finish(s) } else { NSSound.beep() }
            }
            return nil
        }
    }

    private func finish(_ s: Shortcut?) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        Hotkeys.shared.set(s, for: shortcutAction)
        show()
    }

    func cancel() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m)
        monitor = nil
        Hotkeys.shared.register()
        show()
    }
}
