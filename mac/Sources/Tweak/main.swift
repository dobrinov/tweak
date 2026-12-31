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
        if let dir = ProcessInfo.processInfo.environment["TWEAK_PREVIEW"] {
            Composer.renderPreviews(to: dir)
            PickToolbar.renderPreviews(to: dir)
            Recorder.renderPreview(to: dir)
            ConversationWindow.renderPreviews(to: dir)
            Toast.renderPreview(to: dir)
            DemoSetup.renderPreviews(to: dir)
            DemoHUD.renderPreview(to: dir, bridge: bridge)
            exit(0)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = Self.pinImage()
        Overlay.onChange = { [weak self] in self?.updateIcon() }
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        Hotkeys.shared.handler = { [weak self] action in self?.run(action) }
        Hotkeys.shared.register()

        Store.shared.onChange = { Pins.shared.refresh(); ConversationWindow.refresh() }
        Pins.shared.onOpen = { id in
            if let c = Store.shared.conversation(id) { ConversationWindow.toggle(c, near: Pins.shared.frame(of: id)) }
        }
        Pins.shared.onClose = { [weak self] id in self?.closeConversation(id) }
        ConversationWindow.onFollowUp = { [weak self] c, text in self?.followUp(c, text) }
        ConversationWindow.onStop = { [weak self] c in self?.stop(c.id) }
        ConversationWindow.onClose = { [weak self] id in self?.closeConversation(id) }
        ConversationWindow.onReopen = { [weak self] id in
            Store.shared.setClosed(id, false)
            if let c = Store.shared.conversation(id) { self?.tellPage(c, resolved: false) }
        }
        Pins.shared.refresh()

        bridge.onEvent = { [weak self] msg in self?.handleBridge(msg) }
        bridge.onConnect = { [weak self] in self?.syncComments() }
        bridge.start()

        if !UserDefaults.standard.bool(forKey: "launched") {
            UserDefaults.standard.set(true, forKey: "launched")
            if Bundle.main.bundlePath.hasSuffix(".app") { try? SMAppService.mainApp.register() }
            welcome()
        }
    }

    /// tweak://comment, tweak://ask, tweak://screenshot, tweak://record, tweak://repeat, tweak://demo, tweak://settings
    /// (for launchers like Raycast or Alfred, and scripts). tweak://record?area=x,y,w,h starts
    /// from that area (screen points, top-left origin) instead of picking one.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "tweak" {
            switch url.host ?? "" {
            case "comment": run(.comment)
            case "ask": run(.ask)
            case "screenshot": run(.screenshot)
            case "record":
                let area = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "area" }?.value
                let n = area?.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? []
                if n.count == 4, Recorder.current == nil, RecordArea.current == nil, Capture.hasAccess {
                    let rect = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
                    RecordArea.start(rect: rect) { [weak self] r in
                        guard let r else { return }
                        var picked = Inspector.pickArea(r)
                        picked.isArea = true
                        self?.startRecording(rect: r, picked: picked)
                    }
                } else {
                    run(.record)
                }
            case "repeat": run(.repeatArea)
            case "demo":
                // tweak://demo?show=… fills in what Claude should show. A web page can open this
                // link too, so it only fills it in: you pick the app and start it.
                let show = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "show" }?.value
                if let show, DemoRecorder.current == nil, DemoSetup.current == nil { demo(show: String(show.prefix(1000))) } else { run(.demo) }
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
        case .demo: demo()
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
        var picked = picked
        picked.spot = Spot.make(for: picked)
        Composer.open(picked: picked, image: image, ask: ask, thread: thread, bridge: bridge) { [weak self] composer, msg, comment in
            if let spot = composer.picked.spot { Pins.shared.follow(spot, conversation: comment.conversationId) }
            self?.send(msg, comment)
        }
    }

    /// Comments the bridge hasn't confirmed yet, to send again if the connection breaks.
    private var outbox: [String: [String: Any]] = [:]
    /// How long to keep trying before saying it didn't work.
    private static let sendDeadline: TimeInterval = 40

    private func send(_ msg: [String: Any], _ comment: Comment) {
        Store.shared.add(comment)
        updateIcon()
        outbox[comment.id] = msg
        deliver(comment.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sendDeadline) { [weak self] in
            guard let self, self.outbox.removeValue(forKey: comment.id) != nil else { return }
            self.fail(comment.id, "Couldn't reach Claude Code: Tweak's agent bridge isn't answering. Ask again, or quit and reopen Tweak.")
        }
    }

    private func deliver(_ id: String) {
        guard let msg = outbox[id] else { return }
        bridge.send(msg, timeout: 10) { [weak self] reply in
            // The connection broke: it stays in the outbox, and syncComments sends it again.
            guard let self, reply["lost"] == nil else { return }
            self.outbox.removeValue(forKey: id)
            if (reply["type"] as? String) == "error" {
                // An edit without a project already failed with a better reason.
                if Store.shared.comment(id)?.status == .working { self.fail(id, reply["message"] as? String ?? "The bridge refused it.") }
            } else {
                Store.shared.update(id) { if $0.status == .working { $0.progress = "Starting" } }
            }
        }
    }

    private func fail(_ id: String, _ reason: String) {
        Store.shared.update(id) { $0.status = .failed; $0.summary = reason; $0.finished = Date() }
        finished(id)
    }

    /// After (re)connecting: catch up on results we missed, and send what never arrived.
    private func syncComments() {
        // Claude's demo ended with the connection it ran on.
        if let driver = DemoDriver.current, driver.accepted { driven(driver, ["summary": "The connection to Claude Code broke."]) }
        let ids = Store.shared.comments.filter { $0.status == .working }.map(\.id)
        guard !ids.isEmpty else { return }
        bridge.send(["type": "sync", "ids": ids], timeout: 10) { [weak self] reply in
            guard let self, reply["lost"] == nil else { return }
            // A bridge that doesn't know "sync": all we can do is send what wasn't confirmed.
            guard let states = reply["comments"] as? [String: [String: Any]] else { ids.forEach(self.deliver); return }
            for id in ids where Store.shared.comment(id)?.status == .working {
                switch states[id]?["state"] as? String {
                case "running":
                    self.outbox.removeValue(forKey: id)
                case "finished":
                    self.outbox.removeValue(forKey: id)
                    if let event = states[id]?["event"] as? [String: Any] { self.handleBridge(event) }
                default:
                    if self.outbox[id] != nil { self.deliver(id) } else { self.fail(id, "The agent bridge restarted before Claude finished. Ask again.") }
                }
            }
        }
    }

    private func stop(_ id: String) {
        // Not sent yet: nothing to stop over there.
        if outbox.removeValue(forKey: id) != nil { fail(id, "Stopped.") }
        bridge.send(["type": "stop", "commentId": id]) { _ in }
    }

    /// Done with it: the marker goes, the conversation stays in the menu under History.
    private func closeConversation(_ id: String) {
        guard let c = Store.shared.conversation(id), c.closed == nil else { return }
        let wasReading = ConversationWindow.isShowing(id), working = c.status == .working
        Store.shared.setClosed(id, true)
        if working { stop(c.id) }
        tellPage(c, resolved: true)
        ConversationWindow.close(id)
        updateIcon()
        Toast.show(working ? "Stopped and moved to History" : "Moved to History") {
            Store.shared.setClosed(id, false, seen: working ? true : c.seen)
            self.tellPage(c, resolved: false)
            if wasReading { self.openComment(c.id) }
        }
    }

    /// A conversation that started in the browser has its marker there: keep it in step.
    private func tellPage(_ c: Comment, resolved: Bool) {
        if c.inPage == true { bridge.send(["type": "resolved", "commentId": c.conversationId, "resolved": resolved]) { _ in } }
    }

    // MARK: demo

    /// ⌥⇧D: pick the app to record; again (or Record) starts it; again finishes it.
    private func demo(show: String = "") {
        if let d = DemoRecorder.current { finishDemo(d); return }
        if let setup = DemoSetup.current { startDemo(setup.targets); return }
        guard Inspector.trusted else { needAccessibility(); return }
        guard Capture.hasAccess else { needScreenRecording(); return }
        pickDemoApp { [weak self] target in
            guard let self, let target else { return }
            let setup = DemoSetup(first: target, instruction: show)
            DemoSetup.current = setup
            setup.onRecord = { [weak self] targets in self?.startDemo(targets) }
            setup.onInstruct = { [weak self] targets, text in self?.startDemo(targets, instruction: text) }
            setup.onCancel = { DemoSetup.current?.close() }
            setup.onAddApp = { [weak self, weak setup] in
                setup?.hide()
                self?.pickDemoApp { t in
                    if let t { setup?.add(t) } else { setup?.show() }
                }
            }
        }
    }

    /// Click the app a demo records (a browser records its page, a simulator its phone).
    private func pickDemoApp(_ done: @escaping (DemoTarget?) -> Void) {
        Overlay.start(.demo) { result in
            guard let w = result?.window else { return done(nil) }
            done(DemoTarget(window: w))
        }
    }

    private func startDemo(_ targets: [DemoTarget], instruction: String? = nil) {
        DemoSetup.current?.close()
        guard !targets.isEmpty else { return }
        let d = DemoRecorder(bridge: bridge, targets: targets, instruction: instruction)
        d.onChange = { [weak self] in self?.updateIcon() }
        d.onFinishRequest = { [weak self, weak d] in if let d { self?.finishDemo(d) } }
        d.onDiscardRequest = { [weak self, weak d] in
            DemoDriver.current?.stop()
            d?.discard()
            self?.updateIcon()
            Card.show(title: "Demo discarded", subtitle: nil, tint: nil, seconds: 3)
        }
        DemoRecorder.current = d
        d.start()
        updateIcon()
        guard let instruction else { return }
        let driver = DemoDriver(recorder: d, bridge: bridge, instruction: instruction)
        DemoDriver.current = driver
        driver.start { [weak self, weak d] reason in
            DemoDriver.current?.stop()
            d?.discard()
            self?.updateIcon()
            Card.show(title: "Claude can't do the demo", subtitle: reason, tint: .systemRed, seconds: 15)
        }
    }

    /// Claude is done, or gave up. Done: straight on to the prototype. Otherwise it's your call.
    private func driven(_ driver: DemoDriver, _ msg: [String: Any]) {
        let d = driver.recorder
        driver.stop()
        guard DemoRecorder.current === d else { return }
        let title = (msg["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.isEmpty ? Self.truncate(driver.instruction, 60) : title
        Task { @MainActor in
            let any = await d.finish()
            updateIcon()
            if any, (msg["finished"] as? Bool) == true { buildDemo(d, title: name, notes: ""); return }
            let why = msg["summary"] as? String
            guard any else {
                d.discard()
                Card.show(title: "Claude couldn't do the demo", subtitle: why, tint: .systemRed, seconds: 20)
                return
            }
            Card.show(title: "Claude didn't finish the demo", subtitle: why, tint: .systemRed, buttons: [
                .init(title: "Discard") { d.discard() },
                .init(title: "Build what's there", primary: true) { self.buildDemo(d, title: name, notes: "") },
            ], seconds: nil)
        }
    }

    private func finishDemo(_ d: DemoRecorder) {
        DemoDriver.current?.stop()
        Task { @MainActor in
            guard await d.finish() else {
                d.discard()
                updateIcon()
                Card.show(title: "Nothing to build yet", subtitle: "Click through your app while the demo records, then Finish.", tint: nil, seconds: 6)
                return
            }
            updateIcon()
            guard let (title, notes) = askDemoDetails(d) else { d.discard(); return }
            buildDemo(d, title: title, notes: notes)
        }
    }

    private func buildDemo(_ d: DemoRecorder, title: String, notes: String) {
        let msg = d.build(title: title, notes: notes)
        send(msg, Comment(id: d.id, text: "Demo: \(title)", ask: false, status: .working, progress: "Building the prototype…",
                          app: d.apps.joined(separator: " + "), target: "\(d.count) steps", url: d.localURL, project: nil, folder: nil,
                          screenshot: nil, thread: nil, created: Date()))
        // Stays up until the prototype is ready, with what Claude is doing right now.
        let id = d.id
        demoCards[id] = Card.show(title: "Building the prototype: \(title)",
                                  subtitle: "Claude is going through your \(d.count) steps. This usually takes a minute or two; the prototype opens from here when it's ready.",
                                  buttons: [.init(title: "Stop") { [weak self] in self?.bridge.send(["type": "stop", "commentId": id]) { _ in } }],
                                  seconds: nil)
    }

    private var demoCards: [String: Card] = [:]

    /// Title and notes for the prototype, or nil to throw the recording away.
    private func askDemoDetails(_ d: DemoRecorder) -> (String, String)? {
        let alert = NSAlert()
        alert.messageText = "Build a prototype from this demo?"
        let apps = d.apps
        alert.informativeText = "\(d.count) steps in \(apps.isEmpty ? "your app" : apps.joined(separator: " and ")).\n\nNext, Claude rebuilds the screens with your app's real assets and leaves out mistakes and waiting. That takes a minute or two; a card shows how it's going. You get one HTML file, saved next to your screenshots, that plays the demo back step by step or lets people click around."
        let first = d.steps.first { !(($0["window"] as? String) ?? "").isEmpty }
        let title = NSTextField(string: (first?["window"] as? String).map { "Demo: \($0)" } ?? "Demo")
        title.placeholderString = "Title"
        let notes = NSTextField(string: "")
        notes.placeholderString = "Anything Claude should know (optional)"
        for f in [title, notes] { f.translatesAutoresizingMaskIntoConstraints = false; f.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        let stack = NSStackView(views: [title, notes])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 58)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Build prototype")
        alert.addButton(withTitle: "Discard")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = title
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let t = title.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty ? "Demo" : t, notes.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The prototype is ready: copy it next to the screenshots and offer to open it.
    private func demoFinished(_ c: Comment) {
        demoCards.removeValue(forKey: c.id)?.close()
        guard c.status == .done, let src = c.files?.first else {
            Card.show(title: "Couldn't build the demo", subtitle: c.summary, tint: .systemRed, seconds: 15)
            return
        }
        let name = c.text.replacingOccurrences(of: "Demo: ", with: "").replacingOccurrences(of: "/", with: "-")
        let dest = Capture.uniqueURL(in: Capture.saveFolder, name: "Tweak demo - \(name).html")
        let file: URL
        if (try? FileManager.default.copyItem(at: URL(fileURLWithPath: src), to: dest)) != nil { file = dest } else { file = URL(fileURLWithPath: src) }
        Store.shared.update(c.id) { $0.files = [file.path]; $0.closed = Date() }   // it's in Recent captures now
        Store.shared.addCapture(file)
        Card.show(title: "Prototype ready: \(name)", subtitle: c.summary, tint: nil, buttons: [
            .init(title: "GIF") { [weak self] in self?.film(file, .gif) },
            .init(title: "Video") { [weak self] in self?.film(file, .video) },
            .init(title: "Show") { NSWorkspace.shared.activateFileViewerSelecting([file]) },
            .init(title: "Open", primary: true) { NSWorkspace.shared.open(file) },
        ], seconds: 60, onClick: { NSWorkspace.shared.open(file) })
    }

    private var filming = Set<URL>()

    /// A demo as a video or GIF: saved next to it, and copied, ready to paste where it's going.
    private func film(_ page: URL, _ kind: DemoFilm.Kind) {
        guard !filming.contains(page) else { return }
        filming.insert(page)
        Task { @MainActor in
            defer { filming.remove(page) }
            var task: Task<URL, Error>?
            let card = Card.show(title: "Making a \(kind.name) of the demo", subtitle: "Starting", buttons: [.init(title: "Stop") { task?.cancel() }], seconds: nil)
            defer { card.close() }
            let work = Task { try await DemoFilm.make(kind, of: page, in: Capture.saveFolder) { p in card.update(subtitle: "\(Int(p * 100)) %") } }
            task = work
            do {
                let url = try await work.value
                Self.copy(url)
                Store.shared.addCapture(url)
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
                Card.show(title: "\(kind == .gif ? "GIF" : "Video") copied: paste it anywhere", subtitle: "\(size) · also saved to \(url.deletingLastPathComponent().lastPathComponent)",
                          image: kind == .gif ? NSImage(contentsOf: url) : nil, buttons: [
                    .init(title: "Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) },
                    .init(title: "Open", primary: true) { NSWorkspace.shared.open(url) },
                ], seconds: 12, onClick: { NSWorkspace.shared.open(url) })
            } catch is CancellationError {
            } catch {
                Card.show(title: "Couldn't make the \(kind.name)", subtitle: error.localizedDescription, tint: .systemRed, seconds: 15)
            }
        }
    }

    @objc private func filmCapture(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { film(url, item.tag == 0 ? .video : .gif) }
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

    /// Pick an area, adjust it, click Record. The shortcut again starts it from the
    /// adjust step, and stops a recording.
    private func record() {
        if let r = Recorder.current { r.stop(); return }
        if let a = RecordArea.current { a.record(); return }
        guard Capture.hasAccess else { needScreenRecording(); return }
        Overlay.start(.record) { [weak self] result in
            guard let result else { return }
            RecordArea.start(rect: result.picked.frame) { [weak self] rect in
                guard let self, let rect else { return }
                var picked = result.picked
                if rect != result.picked.frame.integral {
                    picked = Inspector.pickArea(rect)
                    picked.isArea = true
                }
                self.startRecording(rect: rect, picked: picked)
            }
        }
    }

    private func startRecording(rect: CGRect, picked: Picked) {
        let r = Recorder(rect: rect, app: picked.app)
        r.onTick = { [weak self] t in self?.statusItem.button?.title = String(format: " %d:%02d", Int(t) / 60, Int(t) % 60) }
        r.onFinish = { [weak self] res in self?.recorded(res, picked: picked) }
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
        if type == "sent" { received(msg); return }
        if let id = msg["demoId"] as? String {
            guard let driver = DemoDriver.current, driver.recorder.id == id else { return }
            switch type {
            case "driveAct": driver.act(msg)
            case "driveProgress": driver.recorder.say(msg["text"] as? String ?? "")
            case "driven": driven(driver, msg)
            default: break
            }
            return
        }
        guard let id = msg["commentId"] as? String, let known = Store.shared.comment(id) else { return }
        switch type {
        case "resolved":
            // Done with in the page, or taken back there.
            if known.inPage == true { Store.shared.setClosed(known.conversationId, (msg["resolved"] as? Bool) != false, seen: true); updateIcon() }
        case "progress":
            Store.shared.update(id) { $0.progress = msg["text"] as? String }
            if let card = demoCards[id], let text = msg["text"] as? String {
                let elapsed = (msg["elapsed"] as? Int).map { $0 >= 60 ? " · \($0 / 60) min \($0 % 60) s" : " · \($0) s" } ?? ""
                card.update(subtitle: text + elapsed)
            }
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

    /// Comments sent with Tweak in the browser: listed here too, next to the others.
    private func received(_ msg: [String: Any]) {
        let project = msg["project"] as? [String: Any]
        for c in msg["comments"] as? [[String: Any]] ?? [] {
            guard let id = c["id"] as? String, let text = c["text"] as? String else { continue }
            let thread = (c["thread"] as? [[String: Any]])?.compactMap { t in
                (t["text"] as? String).map { Turn(role: t["role"] as? String ?? "user", text: $0) }
            }
            Store.shared.put(Comment(id: id, text: text, ask: (c["mode"] as? String) == "ask", status: .working, progress: "Starting",
                                     app: (msg["browser"] as? String) == "circle" ? "Circle" : "Browser", target: c["selector"] as? String ?? "page",
                                     url: c["url"] as? String, project: project?["name"] as? String, folder: project?["folder"] as? String,
                                     thread: thread, created: Date(), conversation: id, inPage: true))
        }
        updateIcon()
    }

    private func finished(_ id: String) {
        updateIcon()
        guard let c = Store.shared.comment(id) else { return }
        // The page shows it itself while you're looking at the browser.
        if c.inPage == true, let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Browser.isBrowser(front) { return }
        if c.id.hasPrefix("demo-") { demoFinished(c); return }
        // Closed, or already being read: no card needed.
        if c.closed != nil || ConversationWindow.isShowing(c.conversationId) { return }
        let open: () -> Void = { [weak self] in self?.openComment(c.id) }
        switch c.status {
        case .done where c.ask:
            Card.show(title: c.headline, subtitle: c.question.map { "You asked: \($0)" }, tint: nil, buttons: [.init(title: "Read the answer", primary: true, action: open)], seconds: 15, onClick: open)
        case .done:
            Card.show(title: c.headline, subtitle: "You asked: \(c.text)", tint: nil, buttons: [.init(title: "Details", action: open)], seconds: 10, onClick: open)
        case .failed:
            Card.show(title: "Didn't work: \(c.question ?? "your question in \(c.app)")", subtitle: c.summary, tint: .systemRed, buttons: [.init(title: "Details", action: open)], seconds: 15, onClick: open)
        case .working: break
        }
    }

    private func openComment(_ id: String) {
        guard let c = Store.shared.comment(id) else { return }
        if c.id.hasPrefix("demo-"), c.status == .done, let f = c.files?.first { NSWorkspace.shared.open(URL(fileURLWithPath: f)); return }
        ConversationWindow.show(Store.shared.conversation(c.conversationId) ?? c, near: Pins.shared.frame(of: c.conversationId))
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
                          project: c.project, folder: c.folder, screenshot: c.screenshot, thread: thread, created: Date(), conversation: c.conversationId, anchor: c.anchor))
    }

    // MARK: permissions and first run

    /// macOS's own prompt is shown once ever; after that only our card, which never covers
    /// what you are about to point at. If the switch is already on in Settings, the entry is
    /// for an older build of Tweak (macOS ties it to the signature), so say how to fix that.
    private func needAccessibility() {
        askOnce("askedAccessibility") { Inspector.promptForAccess() }
        Card.show(title: "Tweak needs Accessibility to see what you point at",
                  subtitle: "Turn Tweak on in Privacy & Security › Accessibility. Already on? That's an older build: select it, remove it with −, and turn the new one on. You can still pick an area or a window meanwhile.",
                  buttons: [.init(title: "Open Settings", primary: true) {
                      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                  }], seconds: 14)
    }

    private func needScreenRecording() {
        askOnce("askedScreenRecording") { Capture.requestAccess() }
        Card.show(title: "Tweak needs Screen Recording for pictures",
                  subtitle: "Turn Tweak on in Privacy & Security › Screen & System Audio Recording, then try again. Already on? Remove the old entry with − and turn the new one on.",
                  buttons: [.init(title: "Open Settings", primary: true) {
                      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                  }], seconds: 15)
    }

    private func askOnce(_ key: String, _ prompt: () -> Void) {
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        prompt()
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

        let actions: [(Action, String)] = [(.comment, "text.bubble"), (.ask, "questionmark.bubble"), (.screenshot, "viewfinder"),
                                           (.record, Recorder.current == nil ? "record.circle" : "stop.circle"),
                                           (.demo, DemoRecorder.current == nil ? "play.rectangle" : "checkmark.rectangle")]
        for (a, icon) in actions {
            let title = switch a {
            case .record: Recorder.current == nil ? "Record GIF" : "Stop recording"
            case .demo: DemoRecorder.current.map { "Finish the demo (\($0.count) steps)" } ?? (DemoSetup.current == nil ? "Record a demo" : "Start recording the demo")
            default: a.title
            }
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

        // Open conversations first; everything else is one level down, in History.
        let open = Array(Store.shared.openConversations.prefix(10))
        let shown = Set(open.map(\.id))
        let history = Store.shared.conversations.filter { !shown.contains($0.id) }
        if !open.isEmpty || !history.isEmpty {
            menu.addItem(.separator())
            // What you haven't read yet comes first.
            let new = open.filter(\.isNew), rest = open.filter { !$0.isNew }
            for (title, group) in [("New", new), (new.isEmpty ? "Conversations" : "Open", rest)] where !group.isEmpty {
                menu.addItem(Self.sectionHeader(title))
                for c in group {
                    menu.addItem(conversationItem(c))
                    let close = NSMenuItem(title: "Done with “\(Self.truncate(c.headline, 34))”", action: #selector(closeConversationItem(_:)), keyEquivalent: "")
                    close.target = self
                    close.representedObject = c.conversationId
                    close.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
                    close.isAlternate = true
                    close.keyEquivalentModifierMask = .option
                    menu.addItem(close)
                }
            }
            if open.isEmpty { menu.addItem(Self.sectionHeader("Conversations")) }
            if !history.isEmpty {
                let item = NSMenuItem(title: "History", action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
                let sub = NSMenu()
                for c in history { sub.addItem(conversationItem(c, dated: true)) }
                item.submenu = sub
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
                if url.pathExtension == "html" {
                    // A demo has more ways to go.
                    let sub = NSMenu()
                    for (i, (title, action)) in [("Open", #selector(openCapture(_:))), ("Copy as video", #selector(filmCapture(_:))),
                                                 ("Copy as GIF", #selector(filmCapture(_:))), ("Show in Finder", #selector(revealCapture(_:)))].enumerated() {
                        let s = NSMenuItem(title: title, action: action, keyEquivalent: "")
                        s.target = self
                        s.representedObject = url
                        s.tag = i - 1
                        sub.addItem(s)
                    }
                    item.submenu = sub
                } else {
                    menu.addItem(alt)
                }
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

    private func conversationItem(_ c: Comment, dated: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: Self.truncate(c.headline, 52), action: #selector(openCommentItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = c.id
        item.toolTip = [c.text, c.summary ?? c.progress].compactMap { $0 }.joined(separator: "\n\n")
        let (symbol, color): (String, NSColor) = switch c.status {
        case .working: ("circle.dashed", .systemBlue)
        case .done: (c.ask ? "bubble.left.fill" : "checkmark.circle.fill", c.ask ? .systemOrange : .systemGreen)
        case .failed: ("exclamationmark.circle.fill", .systemRed)
        }
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(paletteColors: [color]))
        let when = dated ? c.created.formatted(.relative(presentation: .named)) : nil
        if #available(macOS 14.4, *) { item.subtitle = [ConversationWindow.status(c), c.project ?? c.app, when].compactMap { $0 }.joined(separator: " · ") }
        return item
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

    @objc private func closeConversationItem(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { closeConversation(id) }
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
        if let d = DemoRecorder.current {
            statusItem.button?.image = Self.recordImage()
            statusItem.button?.title = " Demo · \(d.count)"
            return
        }
        statusItem.button?.title = ""
        // A speech bubble while you're picking something to comment on (with a ? when asking).
        if let o = Overlay.current, case .comment = o.purpose {
            let img = NSImage(systemSymbolName: o.ask ? "questionmark.bubble.fill" : "text.bubble.fill", accessibilityDescription: "Commenting")?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            img?.isTemplate = true
            statusItem.button?.image = img
            return
        }
        let working = Store.shared.comments.contains { $0.status == .working }
        statusItem.button?.image = Self.pinImage(dot: working)
    }

    /// The pin from the logo, without its tile. A template image, so macOS draws it white
    /// on a dark or tinted menu bar (and dark on a light one, where white would vanish).
    /// With `dot`, a small badge in the corner says Claude is working.
    static func pinImage(dot: Bool = false) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let ctx = NSGraphicsContext.current!.cgContext
            ctx.saveGState()
            // The pin spans 15...49 in the 64-unit logo: fit those 34 units into 16pt, centred.
            ctx.translateBy(x: 1, y: 1); ctx.scaleBy(x: 16 / 34, y: 16 / 34); ctx.translateBy(x: -15, y: -15)
            // M32 15a17 17 0 0 1 0 34H19.5a4.5 4.5 0 0 1-4.5-4.5V32a17 17 0 0 1 17-17z
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 32, y: 15))
            p.addArc(center: CGPoint(x: 32, y: 32), radius: 17, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
            p.addLine(to: CGPoint(x: 19.5, y: 49))
            p.addArc(center: CGPoint(x: 19.5, y: 44.5), radius: 4.5, startAngle: .pi / 2, endAngle: .pi, clockwise: false)
            p.addLine(to: CGPoint(x: 15, y: 32))
            p.addArc(center: CGPoint(x: 32, y: 32), radius: 17, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: false)
            p.closeSubpath()
            ctx.addPath(p); ctx.setFillColor(.black); ctx.fillPath()
            ctx.restoreGState()
            if dot {
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: 11, y: -1, width: 8, height: 8)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 12, y: 0, width: 6, height: 6)).fill()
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
