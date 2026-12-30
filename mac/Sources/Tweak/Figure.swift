import AppKit

/// What Claude is doing, as one flat, dark shape with a white edge. The same pointer as
/// Circle's (ui/agent-figure.js there), so keep the two alike.
enum Figure: String, CaseIterable {
    case fly      // on its way
    case think
    case read
    case type
    case done
    case oops

    /// The bridge says what the agent does in words ("Reading Nav.tsx"); see describeTool in bridge/agent.js.
    init(_ c: Comment) {
        switch c.status {
        case .done: self = .done
        case .failed: self = .oops
        case .working:
            let step = c.progress ?? ""
            if step.hasPrefix("Sending") { self = .fly }
            else if step.hasPrefix("Reading") || step.hasPrefix("Searching") { self = .read }
            else if step.hasPrefix("Editing") { self = .type }
            else { self = .think }
        }
    }

    fileprivate struct Part {
        enum Kind { case solid, round, line }   // filled; filled with rounded corners; a stroke
        var kind: Kind
        var path: CGPath
    }

    /// Drawn around the middle of a square of 100, y down, of which the middle `view` shows.
    fileprivate static let view: CGFloat = 64

    fileprivate var parts: [Part] {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        func circle(_ kind: Part.Kind, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Part {
            Part(kind: kind, path: CGPath(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2), transform: nil))
        }
        func path(_ kind: Part.Kind, _ build: (CGMutablePath) -> Void) -> Part {
            let m = CGMutablePath()
            build(m)
            return Part(kind: kind, path: m)
        }
        switch self {
        case .think: return [circle(.solid, 33, 50, 6.5), circle(.solid, 50, 50, 6.5), circle(.solid, 67, 50, 6.5)]
        case .fly: return [path(.round) { $0.addLines(between: [p(36, 35), p(67, 46), p(54, 53), p(47, 67)]); $0.closeSubpath() }]
        case .read: return [circle(.line, 46, 46, 13.5), path(.line) { $0.addLines(between: [p(56.5, 56.5), p(68, 68)]) }]
        case .type: return [path(.line) {
            $0.move(to: p(41, 29))
            $0.addCurve(to: p(50, 36), control1: p(46, 29), control2: p(50, 31))
            $0.addCurve(to: p(59, 29), control1: p(50, 31), control2: p(54, 29))
            $0.addLines(between: [p(50, 36), p(50, 64)])
            $0.move(to: p(41, 71))
            $0.addCurve(to: p(50, 64), control1: p(46, 71), control2: p(50, 69))
            $0.addCurve(to: p(59, 71), control1: p(50, 69), control2: p(54, 71))
        }]
        case .done: return [path(.line) { $0.addLines(between: [p(33, 51), p(45, 63), p(68, 38)]) }]
        case .oops: return [path(.line) {
            $0.move(to: p(39, 40))
            $0.addCurve(to: p(62, 40), control1: p(39, 26), control2: p(62, 26))
            $0.addCurve(to: p(50, 57), control1: p(62, 48), control2: p(50, 48))
        }, circle(.solid, 50, 70, 5)]
        }
    }
}

/// Shows a figure, moving the way it does in Circle, and pops as it turns into another.
final class FigureLayer: CALayer {
    private static let ink = CGColor(srgbRed: 0x23 / 255, green: 0x2B / 255, blue: 0x3D / 255, alpha: 1)
    private static let edge = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    private(set) var figure: Figure?
    private var unit: CGFloat { bounds.width / Figure.view }

    override init() {
        super.init()
        shadowColor = CGColor(srgbRed: 20 / 255, green: 28 / 255, blue: 50 / 255, alpha: 1)
        shadowOpacity = 0.35
        shadowRadius = 1.5
        shadowOffset = CGSize(width: 0, height: -1)
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    override var contentsScale: CGFloat {
        didSet { sublayers?.forEach { $0.contentsScale = contentsScale } }
    }

    func show(_ new: Figure) {
        guard new != figure else { return }
        let first = figure == nil
        figure = new
        sublayers?.forEach { $0.removeFromSuperlayer() }
        // The figures are drawn with y down, in units of their own.
        let k = unit, middle = bounds.width / 2
        var place = CGAffineTransform(a: k, b: 0, c: 0, d: -k, tx: middle - 50 * k, ty: middle + 50 * k)
        let parts = new.parts
        var made: [[CAShapeLayer]] = []
        for isEdge in [true, false] {
            made.append(parts.map { part in
                let l = CAShapeLayer()
                l.frame = bounds
                l.contentsScale = contentsScale
                l.path = part.path.copy(using: &place)
                let color = isEdge ? Self.edge : Self.ink
                l.fillColor = part.kind == .line ? nil : color
                l.strokeColor = isEdge || part.kind != .solid ? color : nil
                l.lineWidth = k * (isEdge ? (part.kind == .solid ? 6 : 14) : 8)
                l.lineCap = .round
                l.lineJoin = .round
                addSublayer(l)
                return l
            })
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for layers in made {
            for (i, l) in layers.enumerated() { Self.motion(new, part: i, unit: k).map { l.add($0, forKey: "motion") } }
        }
        if !first {
            let pop = CAKeyframeAnimation(keyPath: "transform.scale")
            pop.values = [0.6, 1.1, 1]
            pop.duration = 0.22
            pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
            add(pop, forKey: "pop")
        }
    }

    private static func motion(_ figure: Figure, part: Int, unit k: CGFloat) -> CAAnimation? {
        func keys(_ path: String, _ values: [Any], _ times: [NSNumber], _ seconds: Double, forever: Bool = true) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values
            a.keyTimes = times
            a.duration = seconds
            a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: values.count - 1)
            if forever {
                a.repeatCount = .infinity
                a.isRemovedOnCompletion = false   // go on after the marker was hidden
            }
            return a
        }
        switch figure {
        case .fly: return nil
        case .think:
            // The dots hop one after the other.
            let hop = keys("transform.translation.y", [0, 8 * k, 0, 0], [0, 0.3, 0.6, 1], 1.1)
            hop.timeOffset = 1.1 - 0.14 * Double(part)
            return hop
        case .read:
            let at = { (x: CGFloat, y: CGFloat) in NSValue(size: NSSize(width: x * k, height: y * k)) }
            return keys("transform.translation", [at(0, 0), at(-5, -2), at(0, 0), at(5, 2), at(0, 0)], [0, 0.25, 0.5, 0.75, 1], 1.6)
        case .type: return keys("opacity", [1, 0.35, 1], [0, 0.5, 1], 0.8)
        case .done:
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.duration = 0.4
            draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
            return draw
        case .oops: return keys("transform.rotation.z", [0, 0.17, 0, -0.17, 0], [0, 0.25, 0.5, 0.75, 1], 0.5, forever: false)
        }
    }
}
