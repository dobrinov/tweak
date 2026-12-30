import AppKit
import ApplicationServices

/// What a marker holds on to: a place in a window, plus the element there, so the
/// marker follows it when the page scrolls. The element only lasts while Tweak runs.
struct Spot {
    var anchor: Anchor
    var element: AXUIElement?
    var elementOffset = CGPoint.zero   // the element's corner relative to the window's, when picked
    var scrollArea: AXUIElement?

    /// Call before Tweak puts up its own windows, while what was picked is still as it was.
    static func make(for picked: Picked) -> Spot? {
        let center = CGPoint(x: picked.frame.midX, y: picked.frame.midY)
        guard let win = Inspector.window(at: center), win.app == picked.app else { return nil }
        let origin = win.frame.origin
        var spot = Spot(anchor: Anchor(windowId: win.id, app: win.app, bundleId: picked.bundleId, title: win.title, url: nil,
                                       rect: picked.frame.offsetBy(dx: -origin.x, dy: -origin.y)))
        guard let el = picked.element ?? Inspector.element(at: center)?.0 else { return spot }
        spot.anchor.url = Inspector.pageURL(of: el)
        if let f = Inspector.frame(el) {
            spot.element = el
            spot.elementOffset = CGPoint(x: f.minX - origin.x, y: f.minY - origin.y)
            AXUIElementSetMessagingTimeout(el, 0.5)
        }
        var cur: AXUIElement? = el
        var depth = 0
        while let c = cur, depth < 60 {
            if Inspector.string(c, kAXRoleAttribute) == "AXScrollArea" {
                AXUIElementSetMessagingTimeout(c, 0.5)
                spot.scrollArea = c
                break
            }
            cur = Inspector.parent(c)
            depth += 1
        }
        return spot
    }
}

/// Markers on screen where the open conversations started. They stick to the window and
/// the page they were made on, and hide when that isn't what you're looking at.
final class Pins {
    static let shared = Pins()

    var onOpen: ((String) -> Void)?
    var onClose: ((String) -> Void)?

    private var pins: [String: Pin] = [:]     // by conversation
    private let locator = PinLocator()
    private var timer: Timer?
    private var locating = false

    /// Remember the element behind a new conversation, to follow it.
    func follow(_ spot: Spot, conversation: String) { locator.follow(spot, conversation: conversation) }

    /// The markers follow the store: one per open conversation that has a place.
    func refresh() {
        let open = Store.shared.openConversations.filter { $0.anchor != nil }
        let ids = Set(open.map(\.conversationId))
        for (id, pin) in pins where !ids.contains(id) {
            pin.panel.orderOut(nil)
            pins.removeValue(forKey: id)
        }
        for c in open {
            let id = c.conversationId
            if pins[id] == nil {
                pins[id] = Pin(onClick: { [weak self] in self?.onOpen?(id) }, onClose: { [weak self] in self?.onClose?(id) })
            }
            pins[id]?.show(c)
        }
        if pins.isEmpty { timer?.invalidate(); timer = nil } else if timer == nil, !locating { locate() }
    }

    /// Where a conversation's marker is right now, if it's showing.
    func frame(of conversation: String) -> NSRect? {
        guard let p = pins[conversation]?.panel, p.isVisible else { return nil }
        return p.frame.insetBy(dx: Pin.margin, dy: Pin.margin)
    }

    private func locate() {
        timer?.invalidate()
        timer = nil
        let anchors = Store.shared.openConversations.compactMap { c in c.anchor.map { (c.conversationId, $0) } }
        guard !anchors.isEmpty else { return }
        locating = true
        locator.locate(anchors) { [weak self] points in
            guard let self else { return }
            self.locating = false
            let moved = self.place(points, order: anchors.map(\.0))
            guard !self.pins.isEmpty else { return }
            // Keep up while something moves; look now and then otherwise.
            let t = Timer(timeInterval: moved ? 0.03 : 0.25, repeats: false) { [weak self] _ in self?.locate() }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    private func place(_ points: [String: CGPoint], order: [String]) -> Bool {
        var moved = false
        var taken: [CGPoint] = []
        for id in order {
            guard let pin = pins[id] else { continue }
            guard var p = points[id] else {
                if pin.panel.isVisible { pin.panel.orderOut(nil) }
                continue
            }
            // Several on the same spot sit side by side.
            while taken.contains(where: { hypot($0.x - p.x, $0.y - p.y) < 24 }) { p.x -= 30 }
            taken.append(p)
            let size = pin.panel.frame.size
            let origin = NSPoint(x: p.x - size.width / 2, y: Geometry.primaryHeight - p.y - size.height / 2)
            if pin.panel.frame.origin != origin {
                moved = moved || pin.panel.isVisible
                pin.panel.setFrameOrigin(origin)
            }
            if !pin.panel.isVisible { pin.panel.orderFrontRegardless() }
        }
        return moved
    }
}

/// Finds where each marker belongs. Accessibility calls wait for the other app, so
/// everything here runs on its own queue.
final class PinLocator {
    private let queue = DispatchQueue(label: "tweak.pins", qos: .userInitiated)
    private var spots: [String: Spot] = [:]
    private var scrolled: [String: CGPoint] = [:]     // how far the element has moved in its window
    private var pages: [String: (url: String?, title: String, at: TimeInterval)] = [:]

    func follow(_ spot: Spot, conversation: String) { queue.async { self.spots[conversation] = spot } }

    func locate(_ anchors: [(String, Anchor)], done: @escaping ([String: CGPoint]) -> Void) {
        queue.async {
            let windows = Inspector.windows()
            var out: [String: CGPoint] = [:]
            for (id, anchor) in anchors { out[id] = self.point(id, anchor, windows) }
            DispatchQueue.main.async { done(out) }
        }
    }

    private func point(_ id: String, _ anchor: Anchor, _ windows: [ScreenWindow]) -> CGPoint? {
        guard let win = Self.window(for: anchor, in: windows) else { return nil }
        var alive = false
        var clip = win.frame
        if let spot = spots[id], win.id == spot.anchor.windowId {
            if let el = spot.element, let f = Inspector.frame(el), f.width > 0 || f.height > 0 {
                alive = true
                scrolled[id] = CGPoint(x: f.minX - win.frame.minX - spot.elementOffset.x, y: f.minY - win.frame.minY - spot.elementOffset.y)
            }
            if let s = spot.scrollArea, let f = Inspector.frame(s), f.width > 40, f.height > 40 { clip = clip.intersection(f) }
        }
        let by = scrolled[id] ?? .zero
        let region = anchor.rect.offsetBy(dx: win.frame.minX + by.x, dy: win.frame.minY + by.y)
        guard let p = Self.pinPoint(region: region, clip: clip),
              windows.first(where: { $0.frame.contains(p) })?.id == win.id else { return nil }
        let visible = region.intersection(clip)
        let page = page(id, anchor, win, at: CGPoint(x: visible.midX, y: visible.midY))
        return Self.samePlace(anchor, title: win.title, page: page, elementAlive: alive) ? p : nil
    }

    /// The page showing there, looked up once a second or when the window's title changes.
    private func page(_ id: String, _ anchor: Anchor, _ win: ScreenWindow, at p: CGPoint) -> String? {
        guard anchor.url != nil else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if let known = pages[id], known.title == win.title, now - known.at < 1 { return known.url }
        let app = AXUIElementCreateApplication(win.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var el: AXUIElement?
        let ok = AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &el) == .success
        let url = ok ? el.flatMap(Inspector.pageURL(of:)) : nil
        pages[id] = (url, win.title, now)
        return url
    }

    // MARK: rules

    /// The same window, or, once that's gone (the app was restarted), one with the same title.
    static func window(for a: Anchor, in windows: [ScreenWindow], exists: (UInt32) -> Bool = windowExists) -> ScreenWindow? {
        if let w = windows.first(where: { $0.id == a.windowId && $0.app == a.app }) { return w }
        guard !a.title.isEmpty, let w = windows.first(where: { $0.app == a.app && $0.title == a.title }), !exists(a.windowId) else { return nil }
        return w
    }

    /// Whether a window is still around somewhere: minimised, or on another Space.
    static func windowExists(_ id: UInt32) -> Bool {
        // The array holds the bare numbers, not objects.
        var value = UnsafeRawPointer(bitPattern: UInt(id))
        guard let ids = CFArrayCreate(nil, &value, 1, nil) else { return false }
        return (CGWindowListCreateDescriptionFromArray(ids) as? [Any])?.isEmpty == false
    }

    /// The region's top-right corner, kept inside what's visible; nil when it's scrolled away.
    static func pinPoint(region: CGRect, clip: CGRect) -> CGPoint? {
        let seen = region.intersection(clip)
        guard !clip.isNull, !seen.isNull, seen.height >= min(8, region.height), seen.width >= min(8, region.width) else { return nil }
        let inner = clip.insetBy(dx: min(18, clip.width / 2), dy: min(18, clip.height / 2))
        return CGPoint(x: min(max(region.maxX, inner.minX), inner.maxX), y: min(max(region.minY, inner.minY), inner.maxY))
    }

    /// Is this still what the comment was about? The page's address says so; without one, the
    /// element being there does, or an unchanged window title.
    static func samePlace(_ a: Anchor, title: String, page: String?, elementAlive: Bool) -> Bool {
        if let was = a.url, let page { return samePage(was, page) }
        if title == a.title || a.title.isEmpty { return true }
        // Another tab: its elements can still answer, so only the title tells.
        if a.url != nil || a.bundleId.map(Browser.isBrowser) == true { return false }
        return elementAlive
    }

    /// Same address, ignoring #section but not #/route.
    static func samePage(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> Substring {
            guard let i = s.firstIndex(of: "#") else { return s[...] }
            let hash = s[s.index(after: i)...]
            return hash.hasPrefix("/") || hash.hasPrefix("!") ? s[...] : s[..<i]
        }
        return key(a) == key(b)
    }
}

/// One marker: the pointer that shows what Claude is doing there. A dot on it means there's
/// something new to read: blue, or red when it failed.
final class Pin {
    static let size: CGFloat = 32
    static let margin: CGFloat = 9     // room for the shadow and for shapes that move

    let panel: NSPanel
    private let view: PinView

    init(onClick: @escaping () -> Void, onClose: @escaping () -> Void) {
        let side = Self.size + Self.margin * 2
        view = PinView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        view.onClick = onClick
        view.onClose = onClose
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = view
    }

    func show(_ c: Comment) { view.show(c) }
}

final class PinView: NSView {
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    private let figure = FigureLayer()
    private let dot = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        let box = bounds.insetBy(dx: Pin.margin, dy: Pin.margin)
        figure.frame = box
        layer?.addSublayer(figure)
        dot.frame = bounds
        dot.path = CGPath(ellipseIn: CGRect(x: box.maxX - 7, y: box.maxY - 7, width: 9, height: 9), transform: nil)
        dot.strokeColor = .white
        dot.lineWidth = 1.5
        dot.isHidden = true
        layer?.addSublayer(dot)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: box, options: [.cursorUpdate, .activeAlways], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ c: Comment) {
        let status = ConversationWindow.status(c)
        toolTip = "\(c.headline.prefix(160))\n\(status)"
        setAccessibilityLabel("Conversation: \(c.headline.prefix(160)), \(status)\(c.isNew ? ", new" : "")")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        figure.show(Figure(c))
        dot.fillColor = c.status == .failed ? CGColor(srgbRed: 0.863, green: 0.149, blue: 0.149, alpha: 1) : CGColor(srgbRed: 0.145, green: 0.388, blue: 0.922, alpha: 1)
        dot.isHidden = !c.isNew
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor else { return }
        figure.contentsScale = scale
        dot.contentsScale = scale
    }

    /// Clicks go through what's fully transparent, and the shapes are thin. This is one step
    /// from that: too faint to see, but enough to make the whole marker clickable.
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(1 / 255).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: Pin.margin, dy: Pin.margin)).fill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        for (title, action) in [("Open", #selector(open)), ("Done", #selector(closeConversation))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    @objc private func open() { onClick?() }
    @objc private func closeConversation() { onClose?() }
}
