import AppKit

/// Renders the agent's Markdown answers: headings, lists, quotes, inline code, bold, italic,
/// links, and fenced code blocks in a tinted box with syntax highlighting.
enum Markdown {
    static func render(_ text: String, size: CGFloat = 13) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        var paragraph: [String] = []

        func flush() {
            guard !paragraph.isEmpty else { return }
            append(out, inline(paragraph.joined(separator: "\n"), size: size), style: para(spacing: 8))
            paragraph = []
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // ```lang … ```
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                let lang = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                out.append(codeBlock(dedent(code).joined(separator: "\n"), lang: lang, size: size))
                continue
            }
            if trimmed.isEmpty { flush(); i += 1; continue }

            // # Heading
            if let m = trimmed.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) {
                flush()
                let level = m.1.count
                let fontSize = level == 1 ? size + 5 : level == 2 ? size + 3 : size + 1
                let s = inline(String(m.2), size: fontSize, weight: .semibold)
                append(out, s, style: para(spacing: 6, before: out.length > 0 ? 6 : 0))
                i += 1
                continue
            }
            // - item, * item, 1. item
            if let m = line.firstMatch(of: #/^(\s*)([-*+•]|\d+[.)])\s+(.*)$/#) {
                flush()
                let depth = CGFloat(m.1.count / 2)
                let ordered = m.2.first?.isNumber == true
                let marker = ordered ? String(m.2) : "•"
                let indent = 18 + depth * 16
                let s = NSMutableAttributedString(string: "\t\(marker)\t", attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor])
                s.append(inline(String(m.3), size: size))
                let p = NSMutableParagraphStyle()
                p.tabStops = [NSTextTab(textAlignment: .right, location: indent - 6), NSTextTab(textAlignment: .left, location: indent)]
                p.headIndent = indent
                p.paragraphSpacing = 3
                p.lineSpacing = 2
                append(out, s, style: p)
                i += 1
                continue
            }
            // > quote
            if trimmed.hasPrefix(">") {
                flush()
                var quote: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quote.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                let s = NSMutableAttributedString(attributedString: inline(quote.joined(separator: "\n"), size: size))
                s.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: s.length))
                let p = para(spacing: 8)
                p.firstLineHeadIndent = 12
                p.headIndent = 12
                append(out, s, style: p)
                continue
            }
            // --- rule
            if trimmed.firstMatch(of: #/^([-*_])\1{2,}$/#) != nil {
                flush()
                append(out, NSAttributedString(string: "\u{00A0}", attributes: [.font: NSFont.systemFont(ofSize: 4), .strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: NSColor.separatorColor]), style: para(spacing: 8))
                i += 1
                continue
            }
            paragraph.append(line)
            i += 1
        }
        flush()
        // No trailing newline: it would add empty space under the last block.
        while out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    // MARK: Blocks

    private static func para(spacing: CGFloat, before: CGFloat = 0) -> NSMutableParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.paragraphSpacing = spacing
        p.paragraphSpacingBefore = before
        p.lineSpacing = 2
        return p
    }

    private static func append(_ out: NSMutableAttributedString, _ s: NSAttributedString, style: NSParagraphStyle) {
        let m = NSMutableAttributedString(attributedString: s)
        m.append(NSAttributedString(string: "\n"))
        m.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: m.length))
        out.append(m)
    }

    private static func dedent(_ lines: [String]) -> [String] {
        let indents = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }
        guard let n = indents.min(), n > 0 else { return lines }
        return lines.map { String($0.dropFirst(min(n, $0.prefix(while: { $0 == " " || $0 == "\t" }).count))) }
    }

    /// A full-width tinted box (a one-cell text table) holding highlighted code, with the
    /// language in small letters above it.
    private static func codeBlock(_ code: String, lang: String, size: CGFloat) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let table = NSTextTable()
        table.numberOfColumns = 1
        table.collapsesBorders = true
        let block = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
        block.backgroundColor = Palette.codeBackground
        block.setBorderColor(Palette.codeBorder)
        block.setWidth(0.5, type: .absoluteValueType, for: .border)
        block.setWidth(10, type: .absoluteValueType, for: .padding)
        block.setValue(100, type: .percentageValueType, for: .width)
        block.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(12, type: .absoluteValueType, for: .margin, edge: .maxY)

        let p = NSMutableParagraphStyle()
        p.textBlocks = [block]
        p.lineSpacing = 2
        p.lineBreakMode = .byWordWrapping

        let body = NSMutableAttributedString()
        if !lang.isEmpty {
            body.append(NSAttributedString(string: lang.uppercased() + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: size - 3, weight: .semibold),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .kern: 0.6,
            ]))
        }
        body.append(Highlighter.highlight(code, lang: lang, size: size - 1))
        body.append(NSAttributedString(string: "\n"))
        body.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: body.length))
        out.append(body)
        return out
    }

    // MARK: Inline

    private static let inlinePattern = try! NSRegularExpression(pattern: #"`([^`\n]+)`|\*\*(.+?)\*\*|__(.+?)__|(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?!\w)|(?<![\w_])_(?!\s)(.+?)(?<!\s)_(?![\w_])|~~(.+?)~~|\[([^\]]+)\]\(([^)\s]+)\)"#)

    /// `code`, **bold**, *italic* / _italic_, ~~strike~~ and [links](url).
    static func inline(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSAttributedString {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        let out = NSMutableAttributedString()
        let ns = text as NSString
        var cursor = 0
        let group = { (m: NSTextCheckingResult, n: Int) -> String? in
            let r = m.range(at: n)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        for m in inlinePattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out.append(NSAttributedString(string: ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)), attributes: [.font: base, .foregroundColor: NSColor.labelColor]))
            if let code = group(m, 1) {
                out.append(NSAttributedString(string: "\u{2009}\(code)\u{2009}", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight),
                    .foregroundColor: Palette.inlineCode,
                    .backgroundColor: Palette.inlineCodeBackground,
                ]))
            } else if let bold = group(m, 2) ?? group(m, 3) {
                out.append(inline(bold, size: size, weight: .semibold))
            } else if let italic = group(m, 4) ?? group(m, 5) {
                let s = NSMutableAttributedString(attributedString: inline(italic, size: size, weight: weight))
                s.enumerateAttribute(.font, in: NSRange(location: 0, length: s.length)) { value, range, _ in
                    guard let f = value as? NSFont else { return }
                    s.addAttribute(.font, value: NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask), range: range)
                }
                out.append(s)
            } else if let strike = group(m, 6) {
                let s = NSMutableAttributedString(attributedString: inline(strike, size: size, weight: weight))
                s.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: s.length))
                out.append(s)
            } else if let label = group(m, 7), let url = group(m, 8) {
                let s = NSMutableAttributedString(attributedString: inline(label, size: size, weight: weight))
                if let u = URL(string: url) { s.addAttribute(.link, value: u, range: NSRange(location: 0, length: s.length)) }
                out.append(s)
            }
            cursor = m.range.location + m.range.length
        }
        let rest = ns.substring(from: cursor)
        out.append(NSAttributedString(string: String(rest), attributes: [.font: base, .foregroundColor: NSColor.labelColor]))
        return out
    }
}

// MARK: - Colours

enum Palette {
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }
    static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
    static let codeBackground = dynamic(light: hex(0xF6F8FA), dark: hex(0x1E1F22))
    static let codeBorder = dynamic(light: hex(0xD8DEE4), dark: hex(0x3A3B3F))
    static let inlineCode = dynamic(light: hex(0xB4235A), dark: hex(0xF08DB0))
    static let inlineCodeBackground = dynamic(light: NSColor.black.withAlphaComponent(0.06), dark: NSColor.white.withAlphaComponent(0.09))

    // Syntax (GitHub-like light, One Dark-like dark).
    static let plain = dynamic(light: hex(0x1F2328), dark: hex(0xD4D7DD))
    static let keyword = dynamic(light: hex(0xCF222E), dark: hex(0xC678DD))
    static let string = dynamic(light: hex(0x0A3069), dark: hex(0x98C379))
    static let number = dynamic(light: hex(0x0550AE), dark: hex(0xD19A66))
    static let comment = dynamic(light: hex(0x6E7781), dark: hex(0x7F848E))
    static let type = dynamic(light: hex(0x953800), dark: hex(0xE5C07B))
    static let function = dynamic(light: hex(0x8250DF), dark: hex(0x61AFEF))
    static let tag = dynamic(light: hex(0x116329), dark: hex(0xE06C75))
    static let attribute = dynamic(light: hex(0x0550AE), dark: hex(0xD19A66))
    static let property = dynamic(light: hex(0x0550AE), dark: hex(0x56B6C2))
}

// MARK: - Syntax highlighting

/// A small tokenizer that is good enough for the snippets in answers: comments, strings,
/// numbers, keywords, types, function calls, JSX/HTML tags and attributes, CSS, YAML keys,
/// JSON keys and shell. It never fails: anything it doesn't know stays plain.
enum Highlighter {
    private static let keywords: Set<String> = [
        // JS / TS
        "const", "let", "var", "function", "return", "if", "else", "for", "while", "do", "switch", "case", "default",
        "break", "continue", "new", "delete", "typeof", "instanceof", "in", "of", "class", "extends", "super", "this",
        "import", "export", "from", "as", "async", "await", "yield", "try", "catch", "finally", "throw", "interface",
        "type", "enum", "implements", "public", "private", "protected", "readonly", "static", "abstract", "declare",
        "namespace", "keyof", "void", "null", "undefined", "true", "false",
        // Swift / Kotlin / Rust / Go
        "func", "struct", "protocol", "extension", "guard", "init", "self", "Self", "nil", "inout", "where", "some", "any",
        "final", "override", "mutating", "lazy", "weak", "fileprivate", "internal", "open", "throws", "rethrows",
        "fun", "val", "sealed", "when", "is", "fn", "mut", "impl", "trait", "pub", "use", "mod",
        "match", "loop", "crate", "package", "defer", "chan",
        // Ruby / Python
        "def", "end", "module", "elsif", "unless", "until", "then", "begin", "rescue", "ensure", "raise", "require",
        "attr_reader", "attr_accessor", "include", "lambda", "proc", "puts", "and", "or", "not", "elif", "pass",
        "with", "None", "True", "False", "global", "nonlocal", "assert", "print",
    ]
    private static let sqlKeywords: Set<String> = [
        "select", "insert", "update", "delete", "into", "values", "from", "where", "join", "left", "right", "inner",
        "outer", "on", "group", "by", "order", "having", "limit", "offset", "create", "table", "alter", "drop", "index",
        "primary", "key", "references", "not", "null", "distinct", "union", "all", "exists", "between", "like", "asc",
        "desc", "and", "or", "as", "in", "is", "set", "true", "false", "case", "when", "then", "else", "end", "with",
    ]
    private static let sqlLangs: Set<String> = ["sql", "psql", "postgres", "mysql", "sqlite"]
    private static let hashComment: Set<String> = ["ruby", "rb", "python", "py", "sh", "bash", "zsh", "shell", "console", "yaml", "yml", "toml", "ini", "dockerfile", "make", "makefile", "r", "perl", "conf", "env", "gitignore", "erb"]
    private static let markup: Set<String> = ["html", "xml", "svg", "vue", "svelte", "erb", "jsx", "tsx", "astro"]
    private static let css: Set<String> = ["css", "scss", "sass", "less"]

    static func highlight(_ code: String, lang: String, size: CGFloat) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let s = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: Palette.plain])
        let ns = code as NSString
        var taken = IndexSet()

        func paint(_ pattern: String, _ color: NSColor, group: Int = 0, options: NSRegularExpression.Options = [], bold: Bool = false, claim: Bool = true) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            for m in re.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
                let r = m.range(at: group)
                guard r.location != NSNotFound, r.length > 0 else { continue }
                if taken.intersects(integersIn: r.location..<(r.location + r.length)) { continue }
                s.addAttribute(.foregroundColor, value: color, range: r)
                if bold { s.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: size, weight: .semibold), range: r) }
                if claim { taken.insert(integersIn: r.location..<(r.location + r.length)) }
            }
        }

        let l = lang.isEmpty ? guess(code) : lang

        // Comments and strings first: nothing inside them gets coloured again.
        if css.contains(l) {
            paint(#"/\*[\s\S]*?\*/"#, Palette.comment)
            paint(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, Palette.string)
            paint(#"(?m)^[ \t]*([^{}\n;:]+?)\s*\{"#, Palette.tag, group: 1)
            paint(#"([\w-]+)\s*:"#, Palette.property, group: 1)
            paint(#"#[0-9a-fA-F]{3,8}\b|-?\b\d+(?:\.\d+)?(?:px|rem|em|%|vh|vw|s|ms|deg|fr)?\b"#, Palette.number)
            paint(#"[@$][\w-]+"#, Palette.keyword)
            return s
        }
        if l == "json" {
            paint(#""(?:[^"\\\n]|\\.)*"(?=\s*:)"#, Palette.property)
            paint(#""(?:[^"\\\n]|\\.)*""#, Palette.string)
            paint(#"-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, Palette.number)
            paint(#"\b(?:true|false|null)\b"#, Palette.keyword)
            return s
        }
        if l == "diff" || l == "patch" {
            paint(#"(?m)^\+.*$"#, Palette.dynamic(light: Palette.hex(0x116329), dark: Palette.hex(0x98C379)))
            paint(#"(?m)^-.*$"#, Palette.dynamic(light: Palette.hex(0xCF222E), dark: Palette.hex(0xE06C75)))
            paint(#"(?m)^@@.*$"#, Palette.function)
            return s
        }

        if hashComment.contains(l) { paint(#"(?m)(?<![\w$&{])#(?![{!]).*$"#, Palette.comment) }
        if sqlLangs.contains(l) { paint(#"--.*$"#, Palette.comment, options: [.anchorsMatchLines]) }
        if !["yaml", "yml", "toml", "ini", "sh", "bash", "zsh", "shell", "console", "env"].contains(l) {
            paint(#"/\*[\s\S]*?\*/"#, Palette.comment)
            paint(#"(?<![:"'\w])//.*$"#, Palette.comment, options: [.anchorsMatchLines])
        }
        if markup.contains(l) { paint(#"<!--[\s\S]*?-->"#, Palette.comment) }
        if ["python", "py"].contains(l) { paint(#"(?:"""[\s\S]*?"""|'''[\s\S]*?''')"#, Palette.string) }
        paint(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`"#, Palette.string)

        if ["yaml", "yml"].contains(l) {
            paint(#"(?m)^[ \t-]*([\w.$/-]+)\s*:"#, Palette.property, group: 1)
            paint(#"(?<=:\s)(?:true|false|null|~)\b"#, Palette.keyword)
            paint(#"(?<=:\s)-?\d+(?:\.\d+)?\b"#, Palette.number)
            return s
        }
        if ["sh", "bash", "zsh", "shell", "console"].contains(l) {
            paint(#"(?m)^\s*\$ "#, Palette.comment)
            paint(#"(?m)(?:^\s*(?:\$\s+)?|[|;&]\s*|\b(?:sudo|then|do)\s+)([\w./-]+)"#, Palette.function, group: 1)
            paint(#"\$\{?[\w@#?*!-]+\}?"#, Palette.property)
            paint(#"(?<=\s)--?[\w-]+"#, Palette.attribute)
            return s
        }

        // JSX / HTML: <Tag, </Tag, attributes.
        if markup.contains(l) || ["js", "javascript", "ts", "typescript", "react", ""].contains(l) {
            paint(#"</?([A-Za-z][\w.:-]*)"#, Palette.tag, group: 1)
            paint(#"(?<=[\s<])([A-Za-z_:][\w:.-]*)(?==)"#, Palette.attribute, group: 1)
        }
        // Ruby symbols, Python decorators, Swift attributes, Rust macros.
        paint(#"(?<![:\w]):[a-zA-Z_]\w*[?!]?"#, Palette.number)
        paint(#"(?m)^\s*(@[\w.]+)"#, Palette.function, group: 1)
        paint(#"\b[a-z_]\w*!(?=\()"#, Palette.function)

        let ci: NSRegularExpression.Options = sqlLangs.contains(l) ? [.caseInsensitive] : []
        let kw = (sqlLangs.contains(l) ? sqlKeywords : keywords).sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        paint(#"(?<![\w.$])(?:"# + kw + #")(?![\w$])"#, Palette.keyword, options: ci)
        paint(#"\b(?:0x[0-9a-fA-F_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#, Palette.number)
        paint(#"\b([a-zA-Z_$][\w$]*[?!]?)(?=\s*\()"#, Palette.function, group: 1)
        paint(#"\b[A-Z][a-zA-Z0-9_]*\b"#, Palette.type)
        paint(#"(?<=\.)([a-zA-Z_$][\w$]*)"#, Palette.property, group: 1, claim: false)
        return s
    }

    /// Picks a language for an unlabelled block from what's in it.
    private static func guess(_ code: String) -> String {
        let t = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("{") || t.hasPrefix("[{") { return "json" }
        if t.hasPrefix("$ ") || t.hasPrefix("npm ") || t.hasPrefix("git ") || t.hasPrefix("cd ") { return "sh" }
        if t.hasPrefix("<") { return "html" }
        if t.contains("def ") && t.contains("end") { return "ruby" }
        if t.firstMatch(of: #/(?m)^[\w-]+:\s/#) != nil && !t.contains("{") && !t.contains(";") { return "yaml" }
        return ""
    }
}
