import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Claude does a demo: it asks (through the bridge) to look, click, type and so on, and
/// this does it in the apps the user picked, with real mouse and keyboard events, telling
/// the recorder about each step first. It never acts outside those apps.
final class DemoDriver {
    static var current: DemoDriver?

    let recorder: DemoRecorder
    let instruction: String
    private let bridge: Bridge
    private var target: DemoTarget
    private var queue: Task<Void, Never>?
    private var stopped = false
    private(set) var accepted = false
    private var controls: [Control] = []
    /// Screenshot pixels per screen point, in the latest look.
    private var scale: CGFloat = 1

    /// Something on the screen Claude can point at by number.
    struct Control {
        let element: AXUIElement
        let role: String
        let name: String
        let value: String?
        let frame: CGRect
    }

    private struct Refused: LocalizedError {
        let errorDescription: String?
        init(_ why: String) { errorDescription = why }
    }

    init(recorder: DemoRecorder, bridge: Bridge, instruction: String) {
        self.recorder = recorder
        self.bridge = bridge
        self.instruction = instruction
        target = recorder.targets[0]
    }

    /// Asks the bridge to start Claude. `failed` gets the reason when it can't.
    func start(failed: @escaping (String) -> Void) {
        // The first step is recorded in a moment, and says which page the demo starts on.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if let self, !self.stopped { self.begin(failed: failed) }
        }
    }

    private func begin(failed: @escaping (String) -> Void) {
        let targets = recorder.targets.map { ["app": $0.app, "device": $0.device] }
        var msg: [String: Any] = ["type": "driveDemo", "demoId": recorder.id, "folder": recorder.folder.path, "instruction": instruction, "targets": targets]
        if let u = recorder.steps.first?["url"] as? String { msg["url"] = u }
        bridge.send(msg, timeout: 15) { [weak self] reply in
            guard let self, !self.stopped else { return }
            guard (reply["type"] as? String) == "error" else { self.accepted = true; return }
            failed(reply["message"] as? String ?? "The agent bridge refused it.")
        }
    }

    /// No more actions, from this moment.
    func stop() {
        guard !stopped else { return }
        stopped = true
        queue?.cancel()
        if DemoDriver.current === self { DemoDriver.current = nil }
        bridge.send(["type": "driveStop"]) { _ in }
    }

    /// One action from Claude. They run one after the other, however they arrive.
    func act(_ msg: [String: Any]) {
        guard let callId = msg["callId"] as? String, let name = msg["name"] as? String else { return }
        let args = msg["args"] as? [String: Any] ?? [:]
        let before = queue
        queue = Task { @MainActor [weak self] in
            await before?.value
            guard let self, !self.stopped else { return }
            var reply: [String: Any] = ["type": "driveResult", "callId": callId]
            do {
                try await self.perform(name, args)
                try self.check()
                let (text, image) = try await self.look()
                reply["text"] = text
                reply["image"] = image
            } catch {
                reply["error"] = error.localizedDescription
            }
            if !self.stopped { self.bridge.send(reply) }
        }
    }

    private func check() throws {
        if stopped || Task.isCancelled { throw Refused("The demo was stopped.") }
    }

    // MARK: actions

    @MainActor
    private func perform(_ name: String, _ a: [String: Any]) async throws {
        let caption = (a["caption"] as? String).map { String($0.prefix(200)) }
        switch name {
        case "look":
            break
        case "click":
            try await bringForward()
            let p = try point(a)
            try await reach(p)
            await recorder.recordClick(at: p, on: control(at: p), caption: caption)
            // The picture took a moment: is it still the same app under there?
            try allowed(p)
            Self.click(p, double: a["double"] as? Bool == true)
        case "type":
            guard let text = a["text"] as? String, !text.isEmpty else { throw Refused("There's no text to type.") }
            try await bringForward()
            let clear = a["clear"] as? Bool == true
            try await recorder.recordTyping(text, caption: caption) {
                if clear {
                    try self.inFront()
                    Self.press(kVK_ANSI_A, .maskCommand)
                    try await Self.pause(0.1)
                }
                let gap = min(0.03, 12 / Double(text.count))   // long texts go faster
                for c in text {
                    try self.check()
                    try self.inFront()
                    Self.type(c)
                    try await Self.pause(gap)
                }
            }
        case "key":
            guard let (code, flags) = Self.parse(a["key"] as? String ?? "") else { throw Refused("I don't know that key.") }
            try Self.allowed(code, flags)
            try await bringForward()
            await recorder.recordKey(code, flags, caption: caption)
            try check()
            try inFront()
            Self.press(code, Self.cgFlags(flags))
        case "scroll":
            try await bringForward()
            let area = try captureArea()
            let p = a["x"] == nil && a["y"] == nil ? CGPoint(x: area.midX, y: area.midY) : try point(a)
            try await reach(p)
            let dx = Self.number(a["right"]) ?? 0, dy = Self.number(a["down"]) ?? 0
            for _ in 0..<10 {
                try check()
                let e = CGEvent(scrollWheelEvent2Source: Self.source, units: .pixel, wheelCount: 2,
                                wheel1: Int32(max(-4000, min(4000, -dy)) / 10), wheel2: Int32(max(-4000, min(4000, -dx)) / 10), wheel3: 0)
                e?.location = p
                e?.post(tap: .cghidEventTap)
                try await Self.pause(0.02)
            }
        case "open_url":
            guard let s = a["url"] as? String, let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { throw Refused("That isn't a web address.") }
            guard target.device == "web" else { throw Refused("\(target.app) isn't a browser. Use switch_app first.") }
            try await bringForward()
            // The address bar isn't part of the demo: the recorder only hears that the page changed.
            try await recorder.recordNavigation(caption: caption) {
                try self.inFront()
                Self.press(kVK_ANSI_L, .maskCommand)
                try await Self.pause(0.25)
                for c in u.absoluteString {
                    try self.check()
                    try self.inFront()
                    Self.type(c)
                    try await Self.pause(0.008)
                }
                try self.inFront()
                Self.press(kVK_ForwardDelete, [])   // what the browser completed after it
                try await Self.pause(0.05)
                try self.inFront()
                Self.press(kVK_Return, [])
                await self.settle()
            }
        case "switch_app":
            let wanted = (a["app"] as? String ?? "").lowercased()
            guard let t = recorder.targets.first(where: { $0.app.lowercased() == wanted }) ?? recorder.targets.first(where: { !wanted.isEmpty && wanted.contains($0.app.lowercased()) }) else {
                throw Refused("Only these are part of the demo: \(recorder.targets.map(\.app).joined(separator: ", ")).")
            }
            target = t
            recorder.caption = caption
            try await bringForward()
            try await Self.pause(0.8)   // the recorder notes the switch once the window is up
        case "wait":
            try await Self.pause(min(15, max(1, Self.number(a["seconds"]) ?? 2)))
        default:
            throw Refused("Tweak can't do “\(name)”. It may be older than its bridge.")
        }
    }

    /// Where a click goes: a control by its number (wherever it is now), or a spot in the latest screenshot.
    private func point(_ a: [String: Any]) throws -> CGPoint {
        let area = try captureArea()
        let p: CGPoint
        if let n = Self.number(a["element"]).map({ Int($0) }) {
            guard n >= 1, n <= controls.count else { throw Refused("There's no control \(n) in the latest look.") }
            guard let f = Inspector.frame(controls[n - 1].element)?.intersection(area), !f.isNull, f.width > 0, f.height > 0 else {
                throw Refused("Control \(n) isn't on the screen any more. Look again.")
            }
            p = CGPoint(x: f.midX, y: f.midY)
        } else if let x = Self.number(a["x"]), let y = Self.number(a["y"]) {
            p = CGPoint(x: area.minX + x / scale, y: area.minY + y / scale)
        } else {
            throw Refused("Say which control, or x and y.")
        }
        guard area.contains(p) else { throw Refused("That's outside what's being recorded.") }
        return p
    }

    /// The control Claude means by a spot. Some browsers only answer “the page” when asked what's there.
    private func control(at p: CGPoint) -> AXUIElement? {
        controls.filter { $0.frame.contains(p) }.sorted { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            .first { Inspector.frame($0.element)?.contains(p) == true }?.element
    }

    /// Only the user answers macOS. A prompt can take the keyboard too, so nothing at all goes out while one is up.
    private func noPrompt() throws {
        if !Inspector.prompts().isEmpty {
            throw Refused("macOS is asking the user something, and only they can answer. Use wait until it's gone; if it stays, stop and say so.")
        }
    }

    private func captureArea() throws -> CGRect {
        guard let w = target.window else { throw Refused("\(target.app) has no window on the screen.") }
        return DemoTarget.captureRect(of: w)
    }

    /// The mouse goes there, the way a hand would move it.
    @MainActor
    private func reach(_ p: CGPoint) async throws {
        recorder.clearHUD(from: p)
        try allowed(p)
        let from = CGEvent(source: nil)?.location ?? p
        for i in 1...14 {
            try check()
            let t = CGFloat(i) / 14, ease = t * t * (3 - 2 * t)
            Self.mouse(.mouseMoved, CGPoint(x: from.x + (p.x - from.x) * ease, y: from.y + (p.y - from.y) * ease))
            try await Self.pause(0.016)
        }
        try await Self.pause(0.12)   // hover styles
    }

    /// Only the picked app, and not one of Tweak's own windows, may be under the mouse.
    private func allowed(_ p: CGPoint) throws {
        try check()
        try noPrompt()
        guard Inspector.window(at: p)?.pid == target.pid else { throw Refused("Another window covers that spot.") }
        let c = Geometry.cocoa(CGRect(origin: p, size: CGSize(width: 1, height: 1))).origin
        if NSApp.windows.contains(where: { $0.isVisible && !$0.ignoresMouseEvents && $0.alphaValue > 0 && $0.frame.contains(c) && $0.level.rawValue >= NSWindow.Level.floating.rawValue }) {
            throw Refused("One of Tweak's own windows covers that spot. Scroll, or click somewhere else on the control.")
        }
    }

    /// Keys go to whatever is in front, so that must be the picked app.
    private func inFront() throws {
        try noPrompt()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else {
            throw Refused("\(target.app) went to the background, so typing stopped. Look again.")
        }
    }

    @MainActor
    private func bringForward() async throws {
        try check()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid else { return }
        NSRunningApplication(processIdentifier: target.pid)?.activate()
        // macOS may ignore an app in the background asking for that; Accessibility may not.
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(target.pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<20 {
            try await Self.pause(0.1)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid { return }
        }
        throw Refused("\(target.app) can't be brought to the front.")
    }

    // MARK: looking

    /// The screen once it has settled: a picture, and the controls on it.
    @MainActor
    private func look() async throws -> (String, String) {
        try await bringForward()
        await settle()
        try check()
        guard let window = target.window else { throw Refused("\(target.app) has no window on the screen.") }
        let area = DemoTarget.captureRect(of: window)
        let shot = try await Capture.image(of: area)
        // Pictures larger than this are scaled down before Claude sees them, and then the spots would be off.
        let width = Int(min(area.width, 1400, 1400 * area.width / max(area.height, 1)))
        let img = DemoRecorder.shrink(shot, maxWidth: max(width, 1))
        guard let jpeg = NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else { throw CaptureError.encode }
        scale = CGFloat(img.width) / area.width

        let pid = target.pid, web = target.device == "web"
        let root = Self.root(pid: pid, web: web, area: area)
        controls = await Task.detached { root.map { Self.controls(in: $0, area: area) } ?? [] }.value

        var lines = ["\(target.app)\(window.title.isEmpty ? "" : ", “\(window.title)”"). The screenshot is \(img.width)×\(img.height) px."]
        if web, let r = root, let u: NSURL = Inspector.attr(r, kAXURLAttribute), let s = u.absoluteString { lines.append("Page: \(s.prefix(300))") }
        lines.append(controls.isEmpty ? "No controls could be read here: use x and y from the screenshot." : "Controls (number, kind, name, middle in the screenshot):")
        for (i, c) in controls.enumerated() {
            let x = Int((c.frame.midX - area.minX) * scale), y = Int((c.frame.midY - area.minY) * scale)
            lines.append("[\(i + 1)] \(c.role)\(c.name.isEmpty ? "" : " “\(c.name)”")\(c.value.map { " = “\($0)”" } ?? "") (\(x), \(y))")
        }
        return (lines.joined(separator: "\n"), jpeg.base64EncodedString())
    }

    /// Waits until the picture stops changing, four seconds at most.
    @MainActor
    private func settle() async {
        try? await Self.pause(0.35)
        var last: [UInt8]?
        for _ in 0..<12 {
            guard !stopped, let area = try? captureArea(), let img = try? await Capture.image(of: area) else { return }
            let now = Self.thumb(img)
            if let last, zip(last, now).filter({ abs(Int($0) - Int($1)) > 6 }).count <= now.count / 400 { return }
            last = now
            try? await Self.pause(0.25)
        }
    }

    private static func thumb(_ img: CGImage) -> [UInt8] {
        let n = 96
        var px = [UInt8](repeating: 0, count: n * n)
        px.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            ctx?.interpolationQuality = .medium
            ctx?.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
        }
        return px
    }

    /// The page in a browser, the window in any other app.
    private static func root(pid: pid_t, web: Bool, area: CGRect) -> AXUIElement? {
        if web, let (el, w) = Inspector.element(at: CGPoint(x: area.midX, y: area.midY)), w.pid == pid {
            var page: AXUIElement?
            var cur: AXUIElement? = el
            var depth = 0
            while let c = cur, depth < 80 {
                if Inspector.string(c, kAXRoleAttribute) == "AXWebArea" { page = c }
                cur = Inspector.parent(c)
                depth += 1
            }
            if let page { return page }
        }
        Inspector.prime(pid)
        let app = AXUIElementCreateApplication(pid)
        return Inspector.attr(app, kAXFocusedWindowAttribute) ?? Inspector.attr(app, kAXMainWindowAttribute)
    }

    private static let kinds: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "text field", "AXTextArea": "text field", "AXSearchField": "search field",
        "AXCheckBox": "checkbox", "AXRadioButton": "radio button", "AXPopUpButton": "menu", "AXMenuButton": "menu", "AXMenuItem": "menu item",
        "AXComboBox": "combo box", "AXSlider": "slider", "AXDisclosureTriangle": "disclosure", "AXTabButton": "tab", "AXSwitch": "switch", "AXIncrementor": "stepper",
    ]

    /// What can be clicked or typed into, as far as it's visible. One round trip per element,
    /// and it gives up after a while: a long page has thousands, and there's always the picture.
    private static func controls(in root: AXUIElement, area: CGRect) -> [Control] {
        let names = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                     kAXChildrenAttribute, kAXSubroleAttribute, kAXPlaceholderValueAttribute]
        let deadline = Date().addingTimeInterval(1.5)
        var out: [Control] = []
        var stack = [root]
        while let el = stack.popLast(), out.count < 150, Date() < deadline {
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, names as CFArray, [], &raw) == .success, let v = raw as? [AnyObject], v.count == names.count else { continue }
            var origin = CGPoint.zero, size = CGSize.zero
            if CFGetTypeID(v[1]) == AXValueGetTypeID() { AXValueGetValue(v[1] as! AXValue, .cgPoint, &origin) }
            if CFGetTypeID(v[2]) == AXValueGetTypeID() { AXValueGetValue(v[2] as! AXValue, .cgSize, &size) }
            let frame = CGRect(origin: origin, size: size)
            // Scrolled out of view, with all that's in it.
            if size.width > 1, size.height > 1, !frame.intersects(area) { continue }
            let role = v[0] as? String ?? ""
            if let kind = kinds[role], size.width > 3, size.height > 3 {
                let secure = (v[7] as? String) == "AXSecureTextField"
                let field = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role)
                var name = [v[3], v[4], v[8]].lazy.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
                if name.isEmpty, !field { name = Inspector.text(in: el, limit: 80) }
                var value = field || role == "AXPopUpButton" ? v[5] as? String : (v[5] as? NSNumber).map { $0.boolValue ? "on" : "off" }
                if !["AXCheckBox", "AXSwitch", "AXRadioButton"].contains(role), !field, role != "AXPopUpButton" { value = nil }
                if secure { value = nil }
                out.append(Control(element: el, role: secure ? "password field" : kind, name: clean(name), value: value.map(clean), frame: frame.intersection(area)))
            }
            if let kids = v[6] as? [AXUIElement] { stack.append(contentsOf: kids.reversed()) }
        }
        return out
    }

    private static func clean(_ s: String) -> String {
        let one = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > 80 ? one.prefix(79) + "…" : one
    }

    // MARK: mouse and keyboard

    private static let tag: Int64 = 0x5457_4B44
    private static let source: CGEventSource? = {
        let s = CGEventSource(stateID: .combinedSessionState)
        s?.userData = tag
        return s
    }()

    /// Whether an event came from here, rather than from the person at the computer.
    static func isOurs(_ e: NSEvent) -> Bool {
        guard let c = e.cgEvent else { return false }
        return c.getIntegerValueField(.eventSourceUserData) == tag
            || c.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier)
    }

    private static func pause(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    private static func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private static func mouse(_ type: CGEventType, _ p: CGPoint, clicks: Int64 = 0) {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
        e?.flags = []
        if clicks > 0 { e?.setIntegerValueField(.mouseEventClickState, value: clicks) }
        e?.post(tap: .cghidEventTap)
    }

    private static func click(_ p: CGPoint, double: Bool) {
        for n in 1...(double ? 2 : 1) {
            mouse(.leftMouseDown, p, clicks: Int64(n))
            mouse(.leftMouseUp, p, clicks: Int64(n))
        }
    }

    private static func press(_ code: Int, _ flags: CGEventFlags, text: String? = nil) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            e?.flags = flags
            if let text {
                let u = Array(text.utf16)
                e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            }
            e?.post(tap: .cghidEventTap)
        }
    }

    /// A character by its real key when the keyboard has one (the iOS Simulator only listens to those).
    private static func type(_ c: Character) {
        if c.isNewline { return press(kVK_Return, []) }
        if c == "\t" { return press(kVK_Tab, []) }
        let k = keys[c]
        press(k?.code ?? 0, k?.flags ?? [], text: String(c))
    }

    /// Which key makes which character, on the keyboard layout in use.
    private static var keys: [Character: (code: Int, flags: CGEventFlags)] {
        guard let input = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let id = TISGetInputSourceProperty(input, kTISPropertyInputSourceID).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        if let cached = keyCache, cached.id == id { return cached.map }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var map: [Character: (code: Int, flags: CGEventFlags)] = [:]
        data.withUnsafeBytes { raw in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for (mods, flags) in [(0, CGEventFlags()), (shiftKey, .maskShift)] {
                for code in 0..<51 {
                    var dead: UInt32 = 0, length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    guard UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), UInt32(mods >> 8) & 0xFF, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &chars) == noErr, length == 1 else { continue }
                    let c = Character(String(utf16CodeUnits: chars, count: 1))
                    if map[c] == nil { map[c] = (code, flags) }
                }
            }
        }
        keyCache = (id, map)
        return map
    }
    private static var keyCache: (id: String, map: [Character: (code: Int, flags: CGEventFlags)])?

    private static let namedKeys: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "escape": kVK_Escape, "esc": kVK_Escape, "tab": kVK_Tab, "space": kVK_Space,
        "backspace": kVK_Delete, "delete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "arrowup": kVK_UpArrow, "arrowdown": kVK_DownArrow, "arrowleft": kVK_LeftArrow, "arrowright": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
    ]

    /// “cmd+shift+k” → the key and its modifiers.
    static func parse(_ s: String) -> (Int, NSEvent.ModifierFlags)? {
        var flags: NSEvent.ModifierFlags = []
        var parts = s.lowercased().replacingOccurrences(of: " ", with: "").components(separatedBy: "+")
        guard let key = parts.popLast(), !key.isEmpty else { return nil }
        for p in parts {
            switch p {
            case "cmd", "command", "meta", "⌘": flags.insert(.command)
            case "shift", "⇧": flags.insert(.shift)
            case "alt", "option", "opt", "⌥": flags.insert(.option)
            case "ctrl", "control", "⌃": flags.insert(.control)
            default: return nil
            }
        }
        if let code = namedKeys[key] { return (code, flags) }
        guard key.count == 1, let k = keys[Character(key)] else { return nil }
        if k.flags.contains(.maskShift) { flags.insert(.shift) }
        return (k.code, flags)
    }

    /// Nothing that leaves or closes the app, and none of Tweak's own shortcuts.
    static func allowed(_ code: Int, _ flags: NSEvent.ModifierFlags) throws {
        let mods = flags.intersection([.command, .option, .control, .shift])
        let leaving = [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M, kVK_Tab, kVK_Space, kVK_Escape, kVK_ANSI_Grave]
        if mods.contains(.command), leaving.contains(code) { throw Refused("That shortcut would leave the app, so it's off during a demo.") }
        if mods.contains(.control), [kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow].contains(code) || mods.contains(.command) {
            throw Refused("That's a macOS shortcut, so it's off during a demo.")
        }
        if Action.allCases.contains(where: { Hotkeys.shared.shortcut(for: $0).map { $0.keyCode == UInt32(code) && $0.flags == mods } ?? false }) {
            throw Refused("That's one of Tweak's own shortcuts.")
        }
    }

    private static func cgFlags(_ f: NSEvent.ModifierFlags) -> CGEventFlags {
        var c: CGEventFlags = []
        if f.contains(.command) { c.insert(.maskCommand) }
        if f.contains(.shift) { c.insert(.maskShift) }
        if f.contains(.option) { c.insert(.maskAlternate) }
        if f.contains(.control) { c.insert(.maskControl) }
        return c
    }
}
