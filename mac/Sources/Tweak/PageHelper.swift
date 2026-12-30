import Foundation

/// Talks to Tweak's dev helper (bridge/helper.js) in your app's page, through the
/// bridge, to learn the DOM element, component and source line behind what you picked.
enum PageHelper {
    static let scriptTag = "<script src=\"http://127.0.0.1:\(Bridge.port)/tweak.js\" async></script>"

    static let installRequest = """
    Add Tweak's dev helper to this app so Tweak can tell which component renders what: load \(scriptTag) \
    in development only, never in production builds (for example in index.html behind a dev check, or in the root layout \
    when NODE_ENV is "development"). Change nothing else.
    """

    static func isLocal(_ url: String?) -> Bool {
        guard let url, let host = URL(string: url)?.host else { return false }
        return ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host)
    }

    /// Whether something in the page can answer: the dev helper, or the Tweak that comes with Circle.
    static func canAsk(_ p: Picked) -> Bool { isLocal(p.url) || (Browser.isCircle(p.bundleId) && p.page != nil) }

    /// A website's own build shortens its component names to "t" or "Xe", which tell nobody anything.
    static func isTelling(_ component: String) -> Bool { component.count > 2 && component.first?.isUppercase == true }

    @MainActor
    static func enrich(_ picked: Picked, bridge: Bridge) async -> Picked {
        guard canAsk(picked) else { return picked }
        let json = { (r: CGRect) in ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height] }
        var msg: [String: Any] = ["type": "inspect", "url": picked.url ?? "", "area": picked.isArea, "rect": json(picked.frame)]
        if let page = picked.page, Browser.isCircle(picked.bundleId) {
            msg["browser"] = "circle"
            msg["page"] = json(page)
        }
        let reply: [String: Any]? = await withCheckedContinuation { cont in
            var done = false
            let finish = { (r: [String: Any]?) in
                if done { return }
                done = true
                cont.resume(returning: r)
            }
            bridge.send(msg) { finish($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { finish(nil) }
        }
        var p = picked
        guard let r = reply, (r["type"] as? String) == "inspected" else { return p }
        let inCircle = r["via"] != nil
        guard (r["found"] as? Bool) == true else {
            p.helperMissing = !inCircle && (r["helpers"] as? Int ?? 0) == 0
            return p
        }
        let local = isLocal(picked.url)

        var lines = [inCircle ? "From the page, via Tweak in Circle:" : "From the page, via Tweak's dev helper:"]
        if let u = r["url"] as? String { p.url = u; lines.append("page: \(u)") }
        if let s = r["selector"] as? String { p.selector = s; lines.append("selector: \(s)") }
        let component = (r["component"] as? String).flatMap { local || isTelling($0) ? $0 : nil }
        if let fw = r["framework"] as? String {
            let chain = (r["chain"] as? [String] ?? []).filter { local || isTelling($0) }.joined(separator: " ‹ ")
            if !chain.isEmpty || component != nil { lines.append("\(fw) component: \(chain.isEmpty ? component! : chain)") }
        }
        p.component = component
        if let src = r["source"] as? [String: Any], let file = src["file"] as? String {
            let line = (src["line"] as? Int).map { ":\($0)" } ?? ""
            p.source = file + line
            let approx = (src["approx"] as? Bool) == true ? " (from a stack trace, so the line may be off a little)" : ""
            lines.append("source: \(file)\(line)\(approx)")
        }
        if let t = r["text"] as? String, !t.isEmpty { lines.append("text: \(t)") }
        if let html = r["html"] as? String { lines.append("HTML:\n\(html)") }
        if let items = r["items"] as? [[String: Any]], !items.isEmpty {
            lines.append("Inside the box:")
            for i in items {
                var l = "- \(i["selector"] as? String ?? "?")"
                if let c = i["component"] as? String { l += " (\(c))" }
                if let h = i["html"] as? String { l += "\n\(h)" }
                lines.append(l)
            }
        }
        p.details = lines.joined(separator: "\n") + "\n\nFrom macOS accessibility:\n" + picked.details
        if let c = p.component {
            let file = p.source.map { " · " + (($0 as NSString).lastPathComponent) } ?? ""
            p.label = "<\(c)>\(file)"
        }
        return p
    }
}
