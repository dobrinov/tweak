import AppKit
import ApplicationServices

/// Screen coordinates here are the Quartz kind: origin at the top-left of the main
/// display, y down. That is what both Accessibility and CGWindowList use.

struct ScreenWindow {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let app: String
    let title: String
}

struct Picked {
    var element: AXUIElement?
    var frame: CGRect
    var app: String
    var bundleId: String?
    var window: String
    var url: String?
    var label: String        // short, for the chip: button “Pay invoice”
    var details: String      // the long description the agent gets
    var selector: String?
    var isArea = false
    var page: CGRect?           // where the web page is on the screen
    var component: String?      // from the dev helper: PayButton
    var source: String?         // src/InvoiceFooter.tsx:41
    var helperMissing = false   // a localhost page without the dev helper
    var spot: Spot?             // where the conversation's marker goes
}

enum Inspector {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func promptForAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    // MARK: windows

    /// The topmost ordinary window under a point that isn't Tweak's.
    static func window(at point: CGPoint) -> ScreenWindow? {
        windows().first { $0.frame.contains(point) }
    }

    static func windows() -> [ScreenWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let id = info[kCGWindowNumber as String] as? CGWindowID else { return nil }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard frame.width > 40, frame.height > 40 else { return nil }
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            // macOS's permission prompts aren't something to comment on.
            if promptOwners.contains(owner) { return nil }
            return ScreenWindow(id: id, pid: pid, frame: frame,
                                app: info[kCGWindowOwnerName as String] as? String ?? "",
                                title: info[kCGWindowName as String] as? String ?? "")
        }
    }

    /// The processes that ask for permissions and passwords on behalf of macOS.
    private static let promptOwners: Set<String> = ["universalAccessAuthWarn", "UserNotificationCenter", "SecurityAgent", "coreautha",
                                                    "CoreServicesUIAgent", "LocalAuthenticationRemoteService", "authorizationhost"]

    /// Where macOS is asking the user something right now, on whatever layer.
    static func prompts() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard promptOwners.contains(info[kCGWindowOwnerName as String] as? String ?? ""),
                  (info[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            return r.width > 40 && r.height > 40 ? r : nil
        }
    }

    // MARK: elements

    private static var primed = Set<pid_t>()

    /// Chrome and Electron apps only build their accessibility tree when asked to.
    static func prime(_ pid: pid_t) {
        guard !primed.contains(pid) else { return }
        primed.insert(pid)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, Browser.isChromium(id) {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    static func element(at point: CGPoint) -> (AXUIElement, ScreenWindow)? {
        guard trusted, let win = window(at: point) else { return nil }
        prime(win.pid)
        let app = AXUIElementCreateApplication(win.pid)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &el) == .success, let el else { return nil }
        return (el, win)
    }

    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? {
        let raw: String? = attr(el, name)
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p: AXValue = attr(el, kAXPositionAttribute), let s: AXValue = attr(el, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &point)
        AXValueGetValue(s, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    static func parent(_ el: AXUIElement) -> AXUIElement? {
        guard let p: AXUIElement = attr(el, kAXParentAttribute) else { return nil }
        let role = string(p, kAXRoleAttribute)
        return role == "AXApplication" ? nil : p
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        let kids: [AXUIElement]? = attr(el, kAXChildrenAttribute)
        return kids ?? []
    }

    /// The page URL when the element is inside a browser's web area.
    static func url(for el: AXUIElement, pid: pid_t) -> String? {
        var cur: AXUIElement? = el
        var depth = 0
        while let c = cur, depth < 60 {
            if string(c, kAXRoleAttribute) == "AXWebArea" {
                if let u: URL = attr(c, kAXURLAttribute) { return u.absoluteString }
                if let u: NSURL = attr(c, kAXURLAttribute) { return u.absoluteString }
            }
            cur = parent(c)
            depth += 1
        }
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { return Browser.activeTabURL(bundleId: id) }
        return nil
    }

    /// The page an element belongs to, from the accessibility tree only (never asks the browser).
    static func pageURL(of el: AXUIElement) -> String? {
        var cur: AXUIElement? = el
        var depth = 0
        while let c = cur, depth < 60 {
            if string(c, kAXRoleAttribute) == "AXWebArea", let u: NSURL = attr(c, kAXURLAttribute) { return u.absoluteString }
            cur = parent(c)
            depth += 1
        }
        return nil
    }

    /// Where the page an element belongs to is on the screen.
    static func pageFrame(of el: AXUIElement) -> CGRect? {
        var cur: AXUIElement? = el
        var found: CGRect?
        var depth = 0
        while let c = cur, depth < 60 {
            // The outermost one: frames inside a page are web areas too.
            if string(c, kAXRoleAttribute) == "AXWebArea" { found = frame(c) ?? found }
            cur = parent(c)
            depth += 1
        }
        return found
    }

    // MARK: describing

    static func label(_ el: AXUIElement) -> String {
        let role = string(el, kAXRoleDescriptionAttribute) ?? string(el, kAXRoleAttribute) ?? "element"
        let name = string(el, kAXTitleAttribute) ?? string(el, kAXDescriptionAttribute) ?? string(el, kAXValueAttribute).map { String($0.prefix(40)) }
        return name.map { "\(role) “\($0.prefix(48))”" } ?? role
    }

    static func selector(_ el: AXUIElement) -> String? {
        let id = string(el, "AXDOMIdentifier")
        let classes: [String] = attr(el, "AXDOMClassList") ?? []
        guard id != nil || !classes.isEmpty else { return nil }
        let tags = ["AXButton": "button", "AXLink": "a", "AXImage": "img", "AXTextField": "input", "AXTextArea": "textarea",
                    "AXHeading": "h", "AXList": "ul", "AXTable": "table", "AXCheckBox": "input", "AXPopUpButton": "select"]
        let tag = tags[string(el, kAXRoleAttribute) ?? ""] ?? ""
        return tag + (id.map { "#\($0)" } ?? "") + classes.prefix(4).map { ".\($0)" }.joined()
    }

    static func text(in el: AXUIElement, limit: Int = 600) -> String {
        var out: [String] = []
        var queue = [el]
        var seen = 0
        var length = 0
        while !queue.isEmpty, seen < 300, length < limit {
            let c = queue.removeFirst()
            seen += 1
            let role = string(c, kAXRoleAttribute)
            if role == "AXStaticText" || role == "AXTextField" || role == "AXTextArea" {
                if let t = string(c, kAXValueAttribute) ?? string(c, kAXTitleAttribute) ?? string(c, kAXDescriptionAttribute) {
                    out.append(t)
                    length += t.count
                }
            }
            queue.append(contentsOf: children(c))
        }
        let joined = out.joined(separator: " · ")
        return joined.count > limit ? String(joined.prefix(limit)) + "…" : joined
    }

    static func describe(_ el: AXUIElement) -> String {
        var lines: [String] = []
        let role = string(el, kAXRoleAttribute) ?? "?"
        let sub = string(el, kAXSubroleAttribute).map { " / \($0)" } ?? ""
        lines.append("role: \(role)\(sub) (\(string(el, kAXRoleDescriptionAttribute) ?? ""))")
        if let t = string(el, kAXTitleAttribute) { lines.append("title: \(t)") }
        if let d = string(el, kAXDescriptionAttribute) { lines.append("label: \(d)") }
        if let h = string(el, kAXHelpAttribute) { lines.append("help: \(h)") }
        if let v = string(el, kAXValueAttribute) { lines.append("value: \(v.prefix(300))") }
        if let i = string(el, kAXIdentifierAttribute) { lines.append("identifier: \(i)") }
        if let i = string(el, "AXDOMIdentifier") { lines.append("DOM id: \(i)") }
        let classes: [String] = attr(el, "AXDOMClassList") ?? []
        if !classes.isEmpty { lines.append("DOM classes: \(classes.joined(separator: " "))") }
        if let f = frame(el) { lines.append("on screen: \(Int(f.width))×\(Int(f.height)) at (\(Int(f.minX)), \(Int(f.minY)))") }
        var path: [String] = []
        var cur = parent(el)
        while let c = cur, path.count < 8 {
            let r = string(c, kAXRoleAttribute) ?? ""
            if r == "AXWindow" { break }
            path.append(label(c))
            cur = parent(c)
        }
        if !path.isEmpty { lines.append("inside: " + path.joined(separator: " › ")) }
        let inner = text(in: el)
        if !inner.isEmpty { lines.append("text inside: \(inner)") }
        return lines.joined(separator: "\n")
    }

    static func pick(_ el: AXUIElement, window: ScreenWindow) -> Picked {
        let f = frame(el) ?? window.frame
        let bundle = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier
        return Picked(element: el, frame: f, app: window.app, bundleId: bundle, window: window.title,
                      url: url(for: el, pid: window.pid), label: label(el), details: describe(el), selector: selector(el), page: pageFrame(of: el))
    }

    /// A box the user drew: sample a grid inside it and describe what's on top there.
    static func pickArea(_ rect: CGRect) -> Picked {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let win = window(at: center)
        var seen: [AXUIElement] = []
        var lines: [String] = ["box: \(Int(rect.width))×\(Int(rect.height)) at (\(Int(rect.minX)), \(Int(rect.minY)))"]
        var url: String?
        if trusted {
            let steps = 5
            for i in 0..<steps {
                for j in 0..<steps {
                    let p = CGPoint(x: rect.minX + rect.width * (CGFloat(i) + 0.5) / CGFloat(steps),
                                    y: rect.minY + rect.height * (CGFloat(j) + 0.5) / CGFloat(steps))
                    guard let (el, w) = element(at: p) else { continue }
                    if seen.contains(where: { CFEqual($0, el) }) { continue }
                    seen.append(el)
                    if url == nil { url = self.url(for: el, pid: w.pid) }
                }
            }
            for el in seen.prefix(14) {
                var line = "- \(label(el))"
                if let s = selector(el) { line += " [\(s)]" }
                let t = text(in: el, limit: 160)
                if !t.isEmpty, !line.contains(t) { line += ": \(t)" }
                lines.append(line)
            }
        }
        let bundle = win.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier }
        return Picked(element: nil, frame: rect, app: win?.app ?? "the screen", bundleId: bundle, window: win?.title ?? "",
                      url: url, label: "area \(Int(rect.width))×\(Int(rect.height))", details: lines.joined(separator: "\n"),
                      selector: nil, isArea: true, page: seen.lazy.compactMap(pageFrame(of:)).first)
    }

    static func pickWindow(_ w: ScreenWindow) -> Picked {
        let bundle = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier
        var url: String?
        var details = "the whole window"
        if trusted, let (el, _) = element(at: CGPoint(x: w.frame.midX, y: w.frame.midY)) {
            url = self.url(for: el, pid: w.pid)
            let t = text(in: el, limit: 400)
            if !t.isEmpty { details += "\ntext near the middle: \(t)" }
        }
        return Picked(element: nil, frame: w.frame, app: w.app, bundleId: bundle, window: w.title, url: url,
                      label: w.title.isEmpty ? "\(w.app) window" : w.title, details: details, selector: nil, isArea: true)
    }
}

enum Browser {
    /// Circle comes with Tweak inside: it can say what's on any page, without the dev helper.
    static func isCircle(_ id: String?) -> Bool {
        id == "dev.circlebrowser.Circle" || id?.hasPrefix("dev.circlebrowser.Circle.") == true
    }

    static func isChromium(_ id: String) -> Bool {
        ["com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.brave.Browser",
         "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "org.chromium.Chromium", "com.operasoftware.Opera"].contains(id)
    }

    static func isBrowser(_ id: String) -> Bool {
        isChromium(id) || isCircle(id) || ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
                           "app.zen-browser.zen", "com.kagi.kagimacOS"].contains(id)
    }

    /// Fallback when the accessibility tree doesn't carry the URL: ask the browser (needs Automation permission once).
    static func activeTabURL(bundleId: String) -> String? {
        let script: String
        if isChromium(bundleId) {
            script = "tell application id \"\(bundleId)\" to return URL of active tab of front window"
        } else if bundleId == "com.apple.Safari" || bundleId == "com.apple.SafariTechnologyPreview" {
            script = "tell application id \"\(bundleId)\" to return URL of current tab of front window"
        } else {
            return nil
        }
        var err: NSDictionary?
        let result = NSAppleScript(source: script)?.executeAndReturnError(&err)
        return result?.stringValue
    }
}
