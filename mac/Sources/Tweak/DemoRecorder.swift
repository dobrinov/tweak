import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Record a demo: while it runs, every click, what you type, and every switch of app,
/// browser tab or page becomes a step, with a screenshot of the window and what Tweak
/// knows about the element (and, on a localhost page with the dev helper, its DOM and
/// component). Finish, and Claude turns the steps into a clickable prototype.
final class DemoRecorder {
    static var current: DemoRecorder?

    let id: String
    let folder: URL
    let targets: [DemoTarget]
    private let bridge: Bridge
    private let started = Date()
    private(set) var steps: [[String: Any]] = []
    private var pending: [Task<Void, Never>] = []
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var poll: Timer?
    private var hud: DemoHUD?

    // What's being typed, until a click, a special key or a pause ends it.
    private struct Typing { var text: String; var element: [String: Any]; var window: ScreenWindow?; var secure: Bool; var url: String? }
    private var typing: Typing?
    private var typingTimer: Timer?

    // Where the user is, to notice a new page or tab that came without a click.
    private var place: (pid: pid_t, title: String)?
    private var lastWindow: ScreenWindow?

    /// What Claude is asked to show, when it does the demo instead of the user.
    let instruction: String?
    /// Claude's caption for the step it's about to take.
    var caption: String?
    /// Claude is typing or opening a page, which gets its own step when it's done.
    private var busy = false

    var onChange: (() -> Void)?
    /// The HUD's Finish and Discard buttons.
    var onFinishRequest: (() -> Void)?
    var onDiscardRequest: (() -> Void)?
    var count: Int { steps.count }

    static var root: URL {
        let u = Paths.support.appendingPathComponent("demos")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    init(bridge: Bridge, targets: [DemoTarget], instruction: String? = nil) {
        self.bridge = bridge
        self.instruction = instruction
        self.targets = targets
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        id = "demo-" + stamp.string(from: Date())
        folder = Self.root.appendingPathComponent(id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // MARK: start and stop

    func start() {
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] e in
            if DemoDriver.isOurs(e) { return }   // Claude's, recorded before it was made
            let p = Geometry.quartz(NSEvent.mouseLocation)
            self?.click(at: p)
        } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            if DemoDriver.isOurs(e) { return }
            // Esc takes the mouse and keyboard back from Claude.
            if DemoDriver.current != nil, Int(e.keyCode) == kVK_Escape { self?.onFinishRequest?(); return }
            let info = (code: Int(e.keyCode), flags: e.modifierFlags, chars: e.characters, plain: e.charactersIgnoringModifiers)
            self?.key(info.code, info.flags, info.chars, info.plain)
        } as Any)
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.activated(app)
        })
        poll = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkPlace()
        }
        hud = DemoHUD(recorder: self)
        // The first step: where the demo starts, as it looks now, in the first app picked.
        if let first = targets.first, let app = NSRunningApplication(processIdentifier: first.pid) {
            app.activate()
            activated(app, first: true)
        }
    }

    private func stopWatching() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers = []
        poll?.invalidate()
        typingTimer?.invalidate()
        hud?.close()
        hud = nil
    }

    func discard() {
        stopWatching()
        if DemoRecorder.current === self { DemoRecorder.current = nil }
        try? FileManager.default.removeItem(at: folder)
        onChange?()
    }

    /// Stops recording, adds how it looks at the end, and waits for the screenshots.
    /// On the main thread: it closes windows.
    @MainActor
    func finish() async -> Bool {
        flushTyping()
        if let w = lastWindow.flatMap({ last in Inspector.windows().first { $0.id == last.id } }) ?? targets.first?.window {
            add(base("end", window: w), window: w)
        }
        hud?.finishing()
        let hud = self.hud
        self.hud = nil
        stopWatching()
        DemoRecorder.current = nil
        onChange?()
        for t in pending { await t.value }
        hud?.close()
        // Only where it started and ended: nothing happened in between.
        return steps.contains { !["start", "end"].contains($0["kind"] as? String ?? "") }
    }

    /// Writes steps.json and asks the bridge to build the prototype.
    func build(title: String, notes: String) -> [String: Any] {
        var doc: [String: Any] = ["title": title, "notes": notes, "started": ISO8601DateFormatter().string(from: started), "steps": steps]
        if let instruction { doc["instruction"] = instruction }
        if let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent("steps.json"))
        }
        var msg: [String: Any] = ["type": "buildDemo", "demoId": id, "folder": folder.path]
        if let url = localURL { msg["url"] = url }
        return msg
    }

    /// The first localhost page in the demo: the bridge finds its project from it.
    var localURL: String? { steps.lazy.compactMap { $0["url"] as? String }.first { PageHelper.isLocal($0) } }
    var apps: [String] { steps.compactMap { $0["app"] as? String }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    var lastLabel: String? { steps.last.flatMap { Self.summary($0) } }

    // MARK: events

    private func click(at p: CGPoint, on known: AXUIElement? = nil) {
        flushTyping()
        // Answering macOS isn't part of the demo.
        if Inspector.prompts().contains(where: { $0.contains(p) }) { return }
        guard let win = Inspector.window(at: p), isTarget(win.pid) else { return }
        var step = base("click", window: win)
        let area = DemoTarget.captureRect(of: win)
        step["point"] = ["x": p.x - area.minX, "y": p.y - area.minY]
        var picked: Picked?
        if let (el, w) = known.map({ ($0, win) }) ?? Inspector.element(at: p) {
            let pk = Inspector.pick(el, window: w)
            picked = pk
            step["element"] = element(pk, in: w)
            if let u = pk.url { step["url"] = u }
        }
        add(step, window: win, picked: picked)
    }

    private func key(_ code: Int, _ flags: NSEvent.ModifierFlags, _ chars: String?, _ plain: String?) {
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, isTarget(front) else { return }
        let mods = flags.intersection([.command, .control, .option])
        // Tweak's own shortcuts aren't part of the demo.
        if !mods.isEmpty, Action.allCases.contains(where: { a in Hotkeys.shared.shortcut(for: a).map { $0.keyCode == UInt32(code) && $0.flags == flags.intersection([.command, .control, .option, .shift]) } ?? false }) { return }
        if mods.isEmpty, code == kVK_Delete {
            if typing != nil { typing!.text = String(typing!.text.dropLast()) }
            return
        }
        let special = [kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                       kVK_ForwardDelete, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown]
        if mods.isEmpty, !special.contains(code), let c = chars, !c.isEmpty,
           c.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            if typing == nil { typing = startTyping() }
            typing?.text += c
            typingTimer?.invalidate()
            typingTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in self?.flushTyping() }
            return
        }
        flushTyping()
        // Moving around with arrows and tab is noise in a demo; Return, Escape and shortcuts are not.
        if mods.isEmpty, [kVK_Tab, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(code) { return }
        guard let w = frontWindow() else { return }
        var step = base("key", window: w)
        var combo = ""
        if flags.contains(.control) { combo += "⌃" }
        if flags.contains(.option) { combo += "⌥" }
        if flags.contains(.shift) { combo += "⇧" }
        if flags.contains(.command) { combo += "⌘" }
        let names: [Int: String] = [kVK_Return: "Return", kVK_ANSI_KeypadEnter: "Enter", kVK_Escape: "Escape", kVK_ForwardDelete: "Delete",
                                    kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_Space: "Space"]
        combo += names[code] ?? (plain?.uppercased() ?? Shortcut.keyName(UInt32(code)))
        step["key"] = combo
        if let (info, url) = focused(in: w) {
            step["element"] = info
            if let url { step["url"] = url }
        }
        add(step, window: w)
    }

    private func startTyping() -> Typing {
        let w = frontWindow()
        var info: [String: Any] = [:]
        var url: String?
        var secure = false
        if let w, let (i, u) = focused(in: w) {
            info = i
            url = u
            secure = (i["secure"] as? Bool) == true
        }
        return Typing(text: "", element: info, window: w, secure: secure, url: url)
    }

    private func flushTyping() {
        typingTimer?.invalidate()
        guard let t = typing else { return }
        typing = nil
        guard !t.text.isEmpty, let w = t.window ?? frontWindow() else { return }
        var step = base("type", window: w)
        step["text"] = t.secure ? String(repeating: "•", count: min(t.text.count, 12)) : t.text
        if t.secure { step["secure"] = true }
        if !t.element.isEmpty { step["element"] = t.element }
        if let u = t.url { step["url"] = u }
        add(step, window: w)
    }

    private func activated(_ app: NSRunningApplication?, first: Bool = false) {
        guard let app, isTarget(app.processIdentifier) else { return }
        flushTyping()
        // Let the app bring its window forward, then see whether a click already covered it.
        DispatchQueue.main.asyncAfter(deadline: .now() + (first ? 0 : 0.5)) { [weak self] in
            guard let self, DemoRecorder.current === self else { return }
            let now = Date().timeIntervalSince(self.started)
            if !first, let last = self.steps.last, (last["pid"] as? Int32) == app.processIdentifier, now - (last["t"] as? Double ?? 0) < 1.5 { return }
            guard let w = Inspector.windows().first(where: { $0.pid == app.processIdentifier }) else { return }
            var step = self.base(first ? "start" : "switchApp", window: w)
            if let u = self.pageURL(in: w) { step["url"] = u }
            self.add(step, window: w)
        }
    }

    /// A new page or tab without a click: the front window's title changed.
    private func checkPlace() {
        guard !busy, typing == nil, let w = frontWindow(), isTarget(w.pid) else { return }
        defer { place = (w.pid, w.title) }
        guard let old = place, old.pid == w.pid, old.title != w.title else { return }
        let now = Date().timeIntervalSince(started)
        if let last = steps.last, now - (last["t"] as? Double ?? 0) < 1.2 { return }
        var step = base("navigate", window: w)
        step["from"] = old.title
        if let u = pageURL(in: w) { step["url"] = u }
        add(step, window: w)
    }

    // MARK: what Claude does

    // Its steps are recorded before the mouse or key goes down, so the picture always
    // shows how it looked then, not halfway to the next screen.

    @MainActor
    func recordClick(at p: CGPoint, on element: AXUIElement?, caption: String?) async {
        self.caption = caption
        click(at: p, on: element)
        await pending.last?.value
    }

    @MainActor
    func recordKey(_ code: Int, _ flags: NSEvent.ModifierFlags, caption: String?) async {
        self.caption = caption
        key(code, flags, nil, Shortcut.keyName(UInt32(code)))
        await pending.last?.value
    }

    /// The field as it is now, then the picture with the text in it.
    @MainActor
    func recordTyping(_ text: String, caption: String?, _ type: () async throws -> Void) async throws {
        flushTyping()
        var t = startTyping()
        busy = true
        defer { busy = false }
        try await type()
        try await Task.sleep(nanoseconds: 150_000_000)
        flushTyping()   // in case the user typed along
        t.text = text
        typing = t
        self.caption = caption
        flushTyping()
        await pending.last?.value
    }

    @MainActor
    func recordNavigation(caption: String?, _ go: () async throws -> Void) async throws {
        flushTyping()
        busy = true
        defer { busy = false }
        let from = frontWindow()?.title
        try await go()
        guard let w = frontWindow(), isTarget(w.pid) else { return }
        var step = base("navigate", window: w)
        if let from { step["from"] = from }
        if let u = pageURL(in: w) { step["url"] = u }
        self.caption = caption
        add(step, window: w)
        place = (w.pid, w.title)
        await pending.last?.value
    }

    /// The bar moves out of the way of a click.
    func clearHUD(from p: CGPoint) { hud?.clear(p) }

    /// What Claude is doing right now, in the bar.
    func say(_ text: String) { hud?.say(text) }

    // MARK: steps

    private func base(_ kind: String, window w: ScreenWindow) -> [String: Any] {
        let app = NSRunningApplication(processIdentifier: w.pid)
        let (device, platform) = Self.device(bundleId: app?.bundleIdentifier, app: w.app)
        var s: [String: Any] = [
            "kind": kind, "t": (Date().timeIntervalSince(started) * 10).rounded() / 10,
            "app": w.app, "pid": w.pid, "window": w.title, "device": device,
            "windowSize": ["w": w.frame.width, "h": w.frame.height],
        ]
        let area = DemoTarget.captureRect(of: w)
        s["viewport"] = ["w": area.width, "h": area.height]
        if let b = app?.bundleIdentifier { s["bundleId"] = b }
        if let platform { s["platform"] = platform }
        return s
    }

    private func element(_ p: Picked, in w: ScreenWindow) -> [String: Any] {
        var e: [String: Any] = ["label": p.label, "describe": String(p.details.prefix(1500))]
        let area = DemoTarget.captureRect(of: w)
        e["frame"] = ["x": p.frame.minX - area.minX, "y": p.frame.minY - area.minY, "w": p.frame.width, "h": p.frame.height]
        if let s = p.selector { e["selector"] = s }
        return e
    }

    /// Numbers the step, takes the window's picture and, on a localhost page, asks the dev helper about the element.
    private func add(_ step: [String: Any], window: ScreenWindow, picked: Picked? = nil) {
        var s = step
        let n = steps.count + 1
        s["n"] = n
        if let caption { s["caption"] = caption }
        caption = nil
        let file = String(format: "step-%02d.png", n)
        s["screenshot"] = file
        let index = steps.count
        steps.append(s)
        lastWindow = window
        hud?.update()
        onChange?()
        let url = folder.appendingPathComponent(file)
        let bridge = bridge
        let area = DemoTarget.captureRect(of: window)
        pending.append(Task { @MainActor [weak self] in
            if let img = try? await Capture.image(of: area), let data = Capture.png(Self.shrink(img, maxWidth: 1600)) {
                try? data.write(to: url)
            } else {
                self?.steps[index]["screenshot"] = nil
            }
            if var p = picked, PageHelper.canAsk(p) {
                p = await PageHelper.enrich(p, bridge: bridge)
                if p.details.hasPrefix("From the page") {
                    self?.steps[index]["dom"] = p.details.components(separatedBy: "\n\nFrom macOS accessibility:").first
                }
            }
        })
    }

    private func isTarget(_ pid: pid_t) -> Bool { targets.contains { $0.pid == pid } }

    private func frontWindow() -> ScreenWindow? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return lastWindow }
        return Inspector.windows().first { $0.pid == pid } ?? lastWindow
    }

    /// The focused element of the front app: what's being typed into or acted on.
    private func focused(in w: ScreenWindow) -> ([String: Any], String?)? {
        let app = AXUIElementCreateApplication(w.pid)
        guard let el: AXUIElement = Inspector.attr(app, kAXFocusedUIElementAttribute) else { return nil }
        let pk = Inspector.pick(el, window: w)
        var info = element(pk, in: w)
        let role = Inspector.string(el, kAXRoleAttribute), sub = Inspector.string(el, kAXSubroleAttribute)
        if role == "AXSecureTextField" || sub == "AXSecureTextField" {
            info["secure"] = true
            info["describe"] = "a password field"
        }
        return (info, pk.url)
    }

    private func pageURL(in w: ScreenWindow) -> String? {
        guard let b = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier, Browser.isBrowser(b) else { return nil }
        if let (el, _) = Inspector.element(at: CGPoint(x: w.frame.midX, y: w.frame.midY)), let u = Inspector.url(for: el, pid: w.pid) { return u }
        return Browser.activeTabURL(bundleId: b)
    }

    static func device(bundleId: String?, app: String) -> (String, String?) {
        if bundleId == "com.apple.iphonesimulator" || app == "Simulator" { return ("mobile", "iOS") }
        if app.localizedCaseInsensitiveContains("emulator") || app.hasPrefix("qemu-system") { return ("mobile", "Android") }
        if let b = bundleId, Browser.isBrowser(b) { return ("web", nil) }
        return ("desktop", nil)
    }

    static func summary(_ s: [String: Any]) -> String {
        let app = s["app"] as? String ?? ""
        let el = (s["element"] as? [String: Any])?["label"] as? String
        switch s["kind"] as? String {
        case "click": return "Clicked \(el ?? "in \(app)")"
        case "type": return (s["secure"] as? Bool) == true ? "Typed a password" : "Typed “\((s["text"] as? String ?? "").prefix(30))”"
        case "key": return "Pressed \(s["key"] as? String ?? "a key")"
        case "switchApp": return "Switched to \(app)"
        case "navigate": return "New page: \(s["window"] as? String ?? app)"
        case "start": return "Started in \(app)"
        default: return "Step"
        }
    }

    static func shrink(_ img: CGImage, maxWidth: Int) -> CGImage {
        guard img.width > maxWidth else { return img }
        let h = Int(CGFloat(img.height) * CGFloat(maxWidth) / CGFloat(img.width))
        guard let ctx = CGContext(data: nil, width: maxWidth, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: maxWidth, height: h))
        return ctx.makeImage() ?? img
    }
}

/// The bar at the top of the screen while a demo records: how many steps, the last one, Finish.
final class DemoHUD {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
    }
    private let panel: Panel
    private weak var recorder: DemoRecorder?
    private let count = label("", size: 13, weight: .semibold, color: .white)
    private let last = label("Click through your app. Each click becomes a step.", size: 12, color: NSColor(white: 0.72, alpha: 1))

    init(recorder: DemoRecorder) {
        self.recorder = recorder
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

        let dot = Box(fill: .systemRed, radius: 5)
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 10), dot.heightAnchor.constraint(equalToConstant: 10)])
        last.lineBreakMode = .byTruncatingTail
        last.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // What Claude says changes all the time: the bar keeps its size.
        (recorder.instruction == nil ? last.widthAnchor.constraint(lessThanOrEqualToConstant: 300) : last.widthAnchor.constraint(equalToConstant: 300)).isActive = true
        let text = NSStackView(views: [count, last])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        let driven = recorder.instruction != nil
        if driven { last.stringValue = "Claude is starting…" }
        let discard = Pill("Discard", style: .secondary, size: .small) { [weak recorder] in
            recorder?.onDiscardRequest?()
        }
        let finish = Pill(driven ? "Stop" : "Finish", style: .primary, symbol: driven ? "stop.fill" : "checkmark", shortcut: driven ? "esc" : nil, size: .small) { [weak recorder] in
            recorder?.onFinishRequest?()
        }
        let row = NSStackView(views: [dot, text, discard, finish])
        row.spacing = 12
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
        update()
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        bg.layoutSubtreeIfNeeded()
        let size = bg.fittingSize
        let vis = screen.visibleFrame
        panel.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.maxY - 48 - 10, width: size.width, height: 48), display: true)
        panel.orderFrontRegardless()
    }

    /// Finish was pressed: say so while the last screenshots are saved.
    func finishing() {
        count.stringValue = "Finishing the demo…"
        last.stringValue = "Saving the last screenshots"
        for case let p as Pill in (panel.contentView?.subviews.first?.subviews ?? []) { p.isEnabled = false }
    }

    func update() {
        guard let r = recorder else { return }
        let steps = "\(r.count) step\(r.count == 1 ? "" : "s")"
        count.stringValue = r.instruction == nil ? "Recording a demo · \(steps)" : "Claude is doing the demo · \(steps)"
        if r.instruction == nil, let l = r.lastLabel { last.stringValue = l }
    }

    static func renderPreview(to folder: String, bridge: Bridge) {
        let r = DemoRecorder(bridge: bridge, targets: [], instruction: "create an invoice")
        let hud = DemoHUD(recorder: r)
        hud.say("Enter the name of the customer you're billing")
        if let v = hud.panel.contentView {
            renderPNG(v, appearance: NSAppearance(named: .darkAqua), to: URL(fileURLWithPath: folder).appendingPathComponent("demo-claude.png"))
        }
        hud.close()
        r.discard()
    }

    func say(_ text: String) { last.stringValue = text }

    /// To the other end of the screen when it covers a spot that's about to be clicked.
    func clear(_ p: CGPoint) {
        let c = Geometry.cocoa(CGRect(origin: p, size: .zero)).origin
        guard panel.frame.insetBy(dx: -12, dy: -12).contains(c), let vis = panel.screen?.visibleFrame else { return }
        let top = panel.frame.midY > vis.midY
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: top ? vis.minY + 10 : vis.maxY - panel.frame.height - 10))
    }

    func close() { panel.orderOut(nil) }
}
