import AppKit

/// Tweak's own look for its windows: a white sheet with a hairline edge and a soft
/// shadow, orange for the one thing to do, monospace for code. Follows dark mode.
extension Theme {
    static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }

    static let surface = dynamic(0xFFFFFF, 0x1E1F23)
    static let surfaceAlt = dynamic(0xF1F1EE, 0x2A2C31)
    static let line = dynamic(0xECECE9, 0x33353B)
    static let fieldLine = dynamic(0xDADAD6, 0x3D4047)
    static let text = dynamic(0x17181A, 0xF2F2F0)
    static let text2 = dynamic(0x5C5F66, 0xA8ABB2)
    static let text3 = dynamic(0x8A8D93, 0x7C7F86)
    static let ok = dynamic(0x2F9E44, 0x51CF66)
    static let accentHover = dynamic(0xA8380A, 0xD9531A)

    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }
}

/// A view that draws a rounded box with colours that follow the appearance.
class Box: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }
    var strokeWidth: CGFloat = 1 { didSet { needsDisplay = true } }

    init(fill: NSColor? = nil, stroke: NSColor? = nil, radius: CGFloat = 0) {
        self.fill = fill
        self.stroke = stroke
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = fill?.cgColor
            layer.borderColor = stroke?.cgColor
        }
        layer.borderWidth = stroke == nil ? 0 : strokeWidth
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
    }
}

/// The window body: rounded, hairline edge. The window itself is borderless and clear.
final class Sheet: Box {
    init() {
        super.init(fill: Theme.surface, stroke: Theme.dynamic(0xD9D9D5, 0x3A3C42), radius: 14)
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Put `sheet` into a borderless, see-through window that still has a shadow.
    static func dress(_ window: NSWindow, with sheet: Sheet) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.contentView = sheet
    }
}

/// A thin line across a stack.
final class Rule: Box {
    init() {
        super.init(fill: Theme.line)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// A button drawn by Tweak: primary (orange), secondary (outlined), plain (just text).
final class Pill: Box {
    enum Style { case primary, secondary, plain }

    let style: Style
    var onClick: (() -> Void)?
    var isEnabled = true { didSet { refresh() } }
    var isOn = false { didSet { refresh() } }
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var hovering = false { didSet { refresh() } }
    private var pressed = false { didSet { refresh() } }

    init(_ title: String, style: Style = .secondary, symbol: String? = nil, shortcut: String? = nil, size: NSControl.ControlSize = .regular,
         onClick: (() -> Void)? = nil) {
        self.style = style
        self.onClick = onClick
        super.init(radius: size == .small ? 7 : 9)
        let small = size == .small
        label.stringValue = title
        label.font = .systemFont(ofSize: small ? 12 : 13, weight: style == .plain ? .medium : .semibold)
        var views: [NSView] = []
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            icon.image = img
            icon.symbolConfiguration = .init(pointSize: small ? 11 : 12, weight: .semibold)
            views.append(icon)
        }
        views.append(label)
        if let shortcut {
            let k = NSTextField(labelWithString: shortcut)
            k.font = Theme.mono(11)
            k.alphaValue = 0.8
            k.textColor = style == .primary ? .white : Theme.text2
            views.append(k)
        }
        let row = NSStackView(views: views)
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let padding: CGFloat = style == .plain ? 4 : (small ? 10 : 14)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: small ? 26 : 32),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue; setAccessibilityLabel(newValue) }
    }

    private func refresh() {
        let fg: NSColor
        switch style {
        case .primary:
            fill = hovering && isEnabled ? Theme.accentHover : Theme.accent
            stroke = nil
            fg = .white
        case .secondary:
            fill = hovering && isEnabled ? Theme.surfaceAlt : Theme.surface
            stroke = Theme.fieldLine
            fg = Theme.text
        case .plain:
            fill = (hovering && isEnabled) || isOn ? Theme.surfaceAlt : nil
            stroke = nil
            fg = isOn ? Theme.text : Theme.text2
        }
        label.textColor = fg
        icon.contentTintColor = fg
        alphaValue = isEnabled ? (pressed ? 0.8 : 1) : 0.4
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false }
    override func mouseDown(with event: NSEvent) { if isEnabled { pressed = true } }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let was = pressed
        pressed = false
        if was, inside, isEnabled { onClick?() }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// In a panel you can drag by its background, a press on a button is still a press.
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .pointingHand) } }
}

/// Edit | Ask, as a pill switch.
final class ModeSwitch: Box {
    var onChange: ((Int) -> Void)?
    private var items: [Box] = []
    private var labels: [NSTextField] = []
    var selected = 0 { didSet { refresh() } }

    init(_ titles: [String]) {
        super.init(fill: Theme.surfaceAlt, radius: 9)
        let row = NSStackView()
        row.spacing = 2
        row.translatesAutoresizingMaskIntoConstraints = false
        for (i, t) in titles.enumerated() {
            let item = Box(radius: 7)
            let l = NSTextField(labelWithString: t)
            l.font = .systemFont(ofSize: 12.5, weight: .semibold)
            l.translatesAutoresizingMaskIntoConstraints = false
            item.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: 12),
                l.trailingAnchor.constraint(equalTo: item.trailingAnchor, constant: -12),
                l.centerYAnchor.constraint(equalTo: item.centerYAnchor),
                item.heightAnchor.constraint(equalToConstant: 26),
            ])
            let click = NSClickGestureRecognizer(target: self, action: #selector(tapped(_:)))
            item.addGestureRecognizer(click)
            item.identifier = NSUserInterfaceItemIdentifier("\(i)")
            item.shadow = NSShadow()
            items.append(item)
            labels.append(l)
            row.addArrangedSubview(item)
        }
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ g: NSClickGestureRecognizer) {
        guard let i = Int(g.view?.identifier?.rawValue ?? "") else { return }
        selected = i
        onChange?(i)
    }

    private func refresh() {
        for (i, item) in items.enumerated() {
            let on = i == selected
            item.fill = on ? Theme.dynamic(0xFFFFFF, 0x41444C) : nil
            item.layer?.shadowOpacity = on ? 0.12 : 0
            item.layer?.shadowRadius = 1.5
            item.layer?.shadowOffset = CGSize(width: 0, height: -1)
            labels[i].textColor = on ? Theme.text : Theme.text2
        }
    }
}

/// A text view that tells its box when it has focus, for an orange edge.
final class FocusTextView: NSTextView {
    var onFocus: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }
}

/// A small icon in a given colour.
func symbol(_ name: String, size: CGFloat = 12, weight: NSFont.Weight = .semibold, color: NSColor = Theme.text2) -> NSImageView {
    let v = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
    v.symbolConfiguration = .init(pointSize: size, weight: weight)
    v.contentTintColor = color
    v.setContentHuggingPriority(.required, for: .horizontal)
    return v
}

func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = Theme.text, mono: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = mono ? Theme.mono(size) : .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    return l
}

/// Draws a view (boxes in layers, plus text and controls) into a PNG. For TWEAK_PREVIEW.
func renderPNG(_ view: NSView, appearance: NSAppearance?, to url: URL, scale: CGFloat = 2) {
    view.appearance = appearance
    view.layoutSubtreeIfNeeded()
    view.setFrameSize(view.fittingSize)
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let size = view.bounds.size
    guard size.width > 0, size.height > 0,
          let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.scaleBy(x: scale, y: scale)
    (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
        view.layer?.render(in: ctx)
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let cg = rep.cgImage { ctx.draw(cg, in: CGRect(origin: .zero, size: size)) }
        }
    }
    if let img = ctx.makeImage() { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url) }
}
