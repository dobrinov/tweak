import AppKit
import ServiceManagement

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let bridge = Bridge()
    private var statusItem: NSStatusItem!
    private var lastArea: (rect: CGRect, app: String)?
    private var recordingSince: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = Self.pinImage()
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        Hotkeys.shared.handler = { [weak self] action in self?.run(action) }
        Hotkeys.shared.register()

        bridge.onEvent = { [weak self] msg in self?.handleBridge(msg) }
        bridge.start()

        if !UserDefaults.standard.bool(forKey: "launched") {
            UserDefaults.standard.set(true, forKey: "launched")
            if Bundle.main.bundlePath.hasSuffix(".app") { try? SMAppService.mainApp.register() }
            welcome()
        }
    }

    /// tweak://comment, tweak://ask, tweak://screenshot, tweak://record, tweak://repeat, tweak://settings
    /// (for launchers like Raycast or Alfred, and scripts).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "tweak" {
            switch url.host ?? "" {
            case "comment": run(.comment)
            case "ask": run(.ask)
            case "screenshot": run(.screenshot)
            case "record": run(.record)
            case "repeat": run(.repeatArea)
            case "settings": openSettings()
            default: break
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        bridge.stop()
    }

    // MARK: actions

    func run(_ action: Action) {
        switch action {
        case .comment: comment(ask: false)
        case .ask: comment(ask: true)
        case .screenshot: screenshot()
        case .record: record()
        case .repeatArea: repeatArea()
        }
    }

    private func comment(ask: Bool) {
        if !Inspector.trusted { needAccessibility() }
        Composer.current?.close()
        Overlay.start(.comment(ask: ask)) { [weak self] result in
            guard let self, let result else { return }
            Task { @MainActor in
                let image = Capture.hasAccess ? await self.image(for: result, padding: result.kind == .element ? 24 : 0) : nil
                let picked = await PageHelper.enrich(result.picked, bridge: self.bridge)
                self.openComposer(picked: picked, image: image, ask: result.ask)
            }
        }
    }

    private func openComposer(picked: Picked, image: CGImage?, ask: Bool, thread: [Turn]? = nil) {
        Composer.open(picked: picked, image: image, ask: ask, thread: thread, bridge: bridge) { [weak self] _, msg, comment in
            self?.send(msg, comment)
        }
    }

    private func send(_ msg: [String: Any], _ comment: Comment) {
        Store.shared.add(comment)
        updateIcon()
        bridge.send(msg) { [weak self] reply in
            if (reply["type"] as? String) == "error" {
                Store.shared.update(comment.id) { $0.status = .failed; $0.summary = reply["message"] as? String ?? "The bridge refused it." }
                self?.finished(comment.id)
            } else {
                Store.shared.update(comment.id) { $0.progress = "Starting" }
            }
        }
    }

    private func image(for result: PickResult, padding: CGFloat) async -> CGImage? {
        if result.kind == .window, let w = result.window {
            return try? await Capture.image(ofWindow: w.id)
        }
        return try? await Capture.image(of: result.picked.frame.insetBy(dx: -padding, dy: -padding))
    }

    private func screenshot() {
        guard Capture.hasAccess else { needScreenRecording(); return }
        Overlay.start(.screenshot) { [weak self] result in
            guard let self, let result else { return }
            Task { @MainActor in
                do {
                    let img: CGImage
                    if result.kind == .window, let w = result.window {
                        img = try await Capture.image(ofWindow: w.id)
                    } else {
                        img = try await Capture.image(of: result.picked.frame)
                    }
                    if result.kind != .window { self.lastArea = (result.picked.frame, result.picked.app) }
                    self.saved(img, picked: result.picked)
                } catch {
                    Card.show(title: "Couldn't take the screenshot", subtitle: error.localizedDescription, tint: .systemRed)
                }
            }
        }
    }

    private func repeatArea() {
        guard Capture.hasAccess else { needScreenRecording(); return }
        guard let last = lastArea else { screenshot(); return }
        Task { @MainActor in
            do {
                let img = try await Capture.image(of: last.rect)
                saved(img, picked: Inspector.pickArea(last.rect))
            } catch {
                Card.show(title: "Couldn't take the screenshot", subtitle: error.localizedDescription, tint: .systemRed)
            }
        }
    }

    private func saved(_ img: CGImage, picked: Picked) {
        do {
            let url = try Capture.save(img, app: picked.app)
            Store.shared.addCapture(url)
            let ns = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
            Card.show(title: url.lastPathComponent, subtitle: "Saved to \(url.deletingLastPathComponent().lastPathComponent)", image: ns, buttons: [
                .init(title: "Copy") { Self.copy(url) },
                .init(title: "Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) },
                .init(title: "Comment", primary: true) { [weak self] in
                    var p = picked
                    p.isArea = true
                    self?.openComposer(picked: p, image: img, ask: false)
                },
            ], seconds: 7, onClick: { NSWorkspace.shared.open(url) })
        } catch {
            Card.show(title: "Couldn't save the screenshot", subtitle: error.localizedDescription, tint: .systemRed)
        }
    }

    private func record() {
        if let r = Recorder.current { r.stop(); return }
        guard Capture.hasAccess else { needScreenRecording(); return }
        Overlay.start(.record) { [weak self] result in
            guard let self, let result else { return }
            let rect = result.picked.frame
            let r = Recorder(rect: rect, app: result.picked.app)
            r.onTick = { [weak self] t in self?.statusItem.button?.title = String(format: " %d:%02d", Int(t) / 60, Int(t) % 60) }
            r.onFinish = { [weak self] res in self?.recorded(res, picked: result.picked) }
            Recorder.current = r
            Task { @MainActor in
                do {
                    try await r.start()
                    self.statusItem.button?.image = Self.recordImage()
                } catch {
                    Recorder.current = nil
                    Card.show(title: "Couldn't start recording", subtitle: error.localizedDescription, tint: .systemRed)
                }
            }
        }
    }

    private func recorded(_ result: Result<URL, Error>, picked: Picked) {
        statusItem.button?.title = ""
        updateIcon()
        switch result {
        case .success(let url):
            Store.shared.addCapture(url)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
            Card.show(title: url.lastPathComponent, subtitle: "\(size) · saved to \(url.deletingLastPathComponent().lastPathComponent)",
                      image: NSImage(contentsOf: url), buttons: [
                .init(title: "Copy") { Self.copy(url) },
                .init(title: "Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) },
                .init(title: "Comment", primary: true) { [weak self] in
                    var p = picked
                    p.isArea = true
                    p.details += "\nA GIF recording of this area is attached: \(url.path)"
                    self?.openComposer(picked: p, image: Self.firstFrame(url), ask: false)
                },
            ], seconds: 12, onClick: { NSWorkspace.shared.open(url) })
        case .failure(let error):
            Card.show(title: "Recording failed", subtitle: error.localizedDescription, tint: .systemRed)
        }
    }

    static func firstFrame(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let n = CGImageSourceGetCount(src)
        return CGImageSourceCreateImageAtIndex(src, max(0, n - 1), nil)
    }

    static func copy(_ url: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if url.pathExtension.lowercased() == "gif", let data = try? Data(contentsOf: url) {
            let item = NSPasteboardItem()
            item.setData(data, forType: NSPasteboard.PasteboardType("com.compuserve.gif"))
            item.setString(url.absoluteString, forType: .fileURL)
            pb.writeObjects([item])
        } else {
            pb.writeObjects([url as NSURL, NSImage(contentsOf: url)].compactMap { $0 })
        }
    }

    // MARK: agent events

    private func handleBridge(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String else { return }
        if type == "bridgeError" {
            Card.show(title: "The agent can't start", subtitle: msg["message"] as? String, tint: .systemRed, seconds: nil)
            return
        }
        guard let id = msg["commentId"] as? String, Store.shared.comment(id) != nil else { return }
        switch type {
        case "progress":
            Store.shared.update(id) { $0.progress = msg["text"] as? String }
        case "done":
            Store.shared.update(id) {
                $0.status = .done
                $0.summary = msg["summary"] as? String
                $0.answer = (msg["answer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                $0.files = msg["files"] as? [String]
                $0.finished = Date()
            }
            finished(id)
        case "failed":
            Store.shared.update(id) { $0.status = .failed; $0.summary = msg["reason"] as? String; $0.finished = Date() }
            finished(id)
        default: break
        }
    }

    private func finished(_ id: String) {
        updateIcon()
        guard let c = Store.shared.comment(id) else { return }
        let open: () -> Void = { [weak self] in self?.openComment(c.id) }
        switch c.status {
        case .done where c.ask:
            Card.show(title: "Answered: \(c.text)", subtitle: c.summary, tint: nil, buttons: [.init(title: "Read the answer", primary: true, action: open)], seconds: 15, onClick: open)
        case .done:
            Card.show(title: "Done: \(c.text)", subtitle: c.summary, tint: nil, buttons: [.init(title: "Details", action: open)], seconds: 10, onClick: open)
        case .failed:
            Card.show(title: "Didn't work: \(c.text)", subtitle: c.summary, tint: .systemRed, buttons: [.init(title: "Details", action: open)], seconds: 15, onClick: open)
        case .working: break
        }
    }

    private func openComment(_ id: String) {
        guard let c = Store.shared.comment(id) else { return }
        CommentWindow.show(c) { [weak self] c, text in self?.followUp(c, text) }
    }

    private func followUp(_ c: Comment, _ text: String) {
        var thread = c.thread ?? []
        thread.append(Turn(role: "user", text: c.text))
        if let a = c.answer ?? c.summary { thread.append(Turn(role: "agent", text: a)) }
        let newId = "mac-" + UUID().uuidString.prefix(8).lowercased()
        var comment: [String: Any] = ["id": newId, "mode": "ask", "text": text, "source": "mac", "app": c.app, "url": c.url ?? "",
                                      "html": "(follow-up on “\(c.target)”)", "thread": thread.map { ["role": $0.role, "text": $0.text] }]
        if let s = c.screenshot { comment["screenshot"] = s }
        var msg: [String: Any] = ["type": "sendBatch", "url": c.url ?? "", "comments": [comment]]
        if let f = c.folder { msg["folder"] = f } else { msg["noProject"] = true }
        send(msg, Comment(id: newId, text: text, ask: true, status: .working, progress: "Sending…", app: c.app, target: c.target, url: c.url,
                          project: c.project, folder: c.folder, screenshot: c.screenshot, thread: thread, created: Date()))
    }

    // MARK: permissions and first run

    private func needAccessibility() {
        Inspector.promptForAccess()
        Card.show(title: "Allow Accessibility to point at things",
                  subtitle: "Turn Tweak on in System Settings › Privacy & Security › Accessibility. Until then you can still pick an area or a window.",
                  buttons: [.init(title: "Open Settings", primary: true) {
                      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                  }], seconds: 12)
    }

    private func needScreenRecording() {
        Capture.requestAccess()
        Card.show(title: "Allow Screen Recording",
                  subtitle: "Turn Tweak on in System Settings › Privacy & Security › Screen & System Audio Recording, then try again.",
                  buttons: [.init(title: "Open Settings", primary: true) {
                      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                  }], seconds: 15)
    }

    private func welcome() {
        let c = Hotkeys.shared.shortcut(for: .comment)?.display ?? "⌥⇧C"
        let s = Hotkeys.shared.shortcut(for: .screenshot)?.display ?? "⌥⇧S"
        let g = Hotkeys.shared.shortcut(for: .record)?.display ?? "⌥⇧G"
        Card.show(title: "Tweak is in your menu bar",
                  subtitle: "\(c) point at something and tell the agent · \(s) screenshot · \(g) record a GIF. It needs Accessibility and Screen Recording.",
                  buttons: [.init(title: "Set up", primary: true) { [weak self] in
                      guard let self else { return }
                      SettingsWindow.show(bridge: self.bridge)
                  }], seconds: nil)
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: bridge.connected ? "Claude Code ready" : "Starting the agent bridge…", action: nil, keyEquivalent: "")
        header.isEnabled = false
        header.image = NSImage(systemSymbolName: bridge.connected ? "circle.fill" : "circle.dotted", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [bridge.connected ? .systemGreen : .secondaryLabelColor]).applying(.init(pointSize: 8, weight: .regular)))
        menu.addItem(header)
        menu.addItem(.separator())

        let actions: [(Action, String)] = [(.comment, "text.bubble"), (.ask, "questionmark.bubble"), (.screenshot, "viewfinder"), (.record, Recorder.current == nil ? "record.circle" : "stop.circle")]
        for (a, icon) in actions {
            let title = a == .record ? (Recorder.current == nil ? "Record GIF" : "Stop recording") : a.title
            let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = a.rawValue
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            if let s = Hotkeys.shared.shortcut(for: a), let ch = Shortcut.keyName(s.keyCode).lowercased().first, Shortcut.keyName(s.keyCode).count == 1 {
                item.keyEquivalent = String(ch)
                item.keyEquivalentModifierMask = s.flags
            }
            menu.addItem(item)
        }

        let comments = Store.shared.comments.prefix(6)
        if !comments.isEmpty {
            menu.addItem(.separator())
            menu.addItem(Self.sectionHeader("Agent"))
            for c in comments {
                let item = NSMenuItem(title: Self.truncate(c.text, 46), action: #selector(openCommentItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = c.id
                item.toolTip = c.summary ?? c.progress
                let (symbol, color): (String, NSColor) = switch c.status {
                case .working: ("circle.dashed", .systemBlue)
                case .done: (c.ask ? "bubble.left.fill" : "checkmark.circle.fill", c.ask ? .systemOrange : .systemGreen)
                case .failed: ("exclamationmark.circle.fill", .systemRed)
                }
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: [color]))
                let sub = c.status == .working ? (c.progress ?? "Working") : (c.status == .failed ? "Failed" : (c.ask ? "Answered" : "Done"))
                if #available(macOS 14.4, *) { item.subtitle = [sub, c.project ?? c.app].joined(separator: " · ") }
                if c.status == .working {
                    let stop = NSMenuItem(title: "Stop", action: #selector(stopComment(_:)), keyEquivalent: "")
                    stop.target = self
                    stop.representedObject = c.id
                    let sm = NSMenu()
                    sm.addItem(stop)
                    item.submenu = sm
                }
                menu.addItem(item)
            }
        }

        let captures = Store.shared.captures.prefix(4)
        if !captures.isEmpty {
            menu.addItem(.separator())
            menu.addItem(Self.sectionHeader("Recent captures"))
            for url in captures {
                let item = NSMenuItem(title: Self.truncate(url.lastPathComponent, 40), action: #selector(openCapture(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
                if let img = NSImage(contentsOf: url) {
                    let thumb = NSImage(size: NSSize(width: 40, height: 26), flipped: false) { r in
                        img.draw(in: r, from: .zero, operation: .copy, fraction: 1)
                        return true
                    }
                    item.image = thumb
                }
                let alt = NSMenuItem(title: "Show in Finder", action: #selector(revealCapture(_:)), keyEquivalent: "")
                alt.target = self
                alt.representedObject = url
                alt.isAlternate = true
                alt.keyEquivalentModifierMask = .option
                menu.addItem(item)
                menu.addItem(alt)
            }
        }

        menu.addItem(.separator())
        let projects = NSMenuItem(title: "Projects", action: nil, keyEquivalent: "")
        let pm = NSMenu()
        let home = NSHomeDirectory()
        for f in Store.shared.projectFolders {
            let i = NSMenuItem(title: f.hasPrefix(home) ? "~" + f.dropFirst(home.count) : f, action: #selector(openProject(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = f
            pm.addItem(i)
        }
        if !Store.shared.projectFolders.isEmpty { pm.addItem(.separator()) }
        let add = NSMenuItem(title: "Add a project folder…", action: #selector(addProject), keyEquivalent: "")
        add.target = self
        pm.addItem(add)
        let note = NSMenuItem(title: "Pages on localhost find their project on their own", action: nil, keyEquivalent: "")
        note.isEnabled = false
        pm.addItem(note)
        projects.submenu = pm
        menu.addItem(projects)

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "Quit Tweak", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    static func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    static func truncate(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n - 1)) + "…" : one
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let a = Action(rawValue: raw) else { return }
        // Let the menu close before the overlay takes the screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.run(a) }
    }

    @objc private func openCommentItem(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { openComment(id) }
    }

    @objc private func stopComment(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        bridge.send(["type": "stop", "commentId": id]) { _ in }
    }

    @objc private func openCapture(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func revealCapture(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    @objc private func openProject(_ item: NSMenuItem) {
        if let f = item.representedObject as? String { NSWorkspace.shared.open(URL(fileURLWithPath: f)) }
    }

    @objc private func addProject() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.message = "Pick a project folder for apps that aren't web pages on localhost"
        NSApp.activate(ignoringOtherApps: true)
        if open.runModal() == .OK, let url = open.url { Store.shared.rememberProject(url.path) }
    }

    @objc private func openSettings() {
        SettingsWindow.show(bridge: bridge)
    }

    // MARK: icon

    private func updateIcon() {
        guard Recorder.current == nil else { return }
        let working = Store.shared.comments.contains { $0.status == .working }
        statusItem.button?.image = Self.pinImage(dot: working)
    }

    /// The comment pin from the logo, as a template so it follows the menu bar's colour.
    static func pinImage(dot: Bool = false) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let p = NSBezierPath()
            // M32 15a17 17 0 0 1 0 34H19.5a4.5 4.5 0 0 1-4.5-4.5V32a17 17 0 0 1 17-17z  (64-unit logo, scaled)
            let s: CGFloat = 18.0 / 40.0, o: CGFloat = -12
            func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: (x + o) * s, y: (y + o) * s) }
            p.move(to: pt(32, 13))
            p.appendArc(withCenter: pt(32, 32), radius: 19 * s, startAngle: -90, endAngle: 90, clockwise: false)
            p.line(to: pt(18, 51))
            p.appendArc(withCenter: pt(18, 46), radius: 5 * s, startAngle: 90, endAngle: 180, clockwise: false)
            p.line(to: pt(13, 32))
            p.appendArc(withCenter: pt(32, 32), radius: 19 * s, startAngle: 180, endAngle: 270, clockwise: false)
            p.close()
            NSColor.black.setFill()
            p.fill()
            if dot {
                NSColor.black.setStroke()
                NSColor.clear.setFill()
                let ring = NSBezierPath(ovalIn: NSRect(x: 12, y: 0, width: 6, height: 6))
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: 11, y: -1, width: 8, height: 8)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                ring.fill()
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    static func recordImage() -> NSImage {
        let img = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { r in
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 2, dy: 2)).fill()
            return true
        }
        img.isTemplate = false
        return img
    }
}
