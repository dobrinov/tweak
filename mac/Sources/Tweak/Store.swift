import Foundation

struct Turn: Codable {
    var role: String  // "user" | "agent"
    var text: String
}

struct Comment: Codable {
    enum Status: String, Codable { case working, done, failed }

    var id: String
    var text: String
    var ask: Bool
    var status: Status
    var progress: String?
    var summary: String?
    var answer: String?
    var files: [String]?
    var app: String
    var target: String
    var url: String?
    var project: String?
    var folder: String?
    var screenshot: String?
    var thread: [Turn]?
    var created: Date
    var finished: Date?
    /// The first comment's id: a follow-up is a new comment in the same conversation.
    var conversation: String?
    var anchor: Anchor?      // where its marker goes on screen
    var seen: Bool?          // the result has been read
    var inPage: Bool?        // made with Tweak in the browser, which has its marker
    var closed: Date?        // closed conversations have no marker and move to History

    var conversationId: String { conversation ?? id }

    /// What an empty question asks.
    static let defaultQuestion = "What is this?"

    /// The question, unless it's just "?" or the like, which says nothing in a list.
    var question: String? {
        text.contains(where: \.isLetter) ? text : nil
    }

    /// What a list calls this conversation: what came out of it, or what you asked until then.
    var headline: String {
        let result = summary.flatMap { $0.isEmpty ? nil : $0 }
        let asked = question ?? "Question in \(app)"
        if id.hasPrefix("demo-") { return text }
        switch status {
        case .done: return result ?? asked
        case .failed: return question ?? result ?? asked
        case .working: return asked
        }
    }

    var isNew: Bool { status != .working && seen != true }
}

/// Where a comment was made: a spot in a window, found again by window, page and title.
struct Anchor: Codable, Equatable {
    var windowId: UInt32
    var app: String
    var bundleId: String?
    var title: String
    var url: String?
    var rect: CGRect         // relative to the window's top-left corner
}

/// Comments and recent captures, kept in Application Support so they survive a restart.
final class Store {
    static let shared = Store()
    var onChange: (() -> Void)?

    private(set) var comments: [Comment] = []
    private(set) var captures: [URL] = []
    private let file = Paths.support.appendingPathComponent("state.json")

    private struct Saved: Codable {
        var comments: [Comment]
        var captures: [String]
    }

    init() {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        // A run that was in progress when Tweak quit won't report back.
        comments = saved.comments.map { c in
            var c = c
            if c.status == .working {
                c.status = .failed
                c.summary = "Tweak quit before the agent finished."
            } else if c.conversation == nil, c.closed == nil {
                c.closed = c.finished ?? c.created   // from before conversations could be closed
            }
            if c.conversation == nil { c.conversation = c.id }
            return c
        }
        captures = saved.captures.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func save() {
        let saved = Saved(comments: Array(comments.prefix(300)), captures: captures.prefix(20).map(\.path))
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file) }
        onChange?()
    }

    func add(_ c: Comment) {
        comments.insert(c, at: 0)
        save()
    }

    /// A comment from the browser: new, or asked again there.
    func put(_ c: Comment) {
        comments.removeAll { $0.id == c.id }
        add(c)
    }

    func update(_ id: String, _ change: (inout Comment) -> Void) {
        guard let i = comments.firstIndex(where: { $0.id == id }) else { return }
        change(&comments[i])
        save()
    }

    func comment(_ id: String) -> Comment? { comments.first { $0.id == id } }

    // MARK: conversations

    /// The latest comment of each conversation, newest first. Earlier turns are in its `thread`.
    var conversations: [Comment] {
        var seen = Set<String>()
        return comments.filter { seen.insert($0.conversationId).inserted }
    }

    var openConversations: [Comment] { conversations.filter { $0.closed == nil } }

    func conversation(_ id: String) -> Comment? { comments.first { $0.conversationId == id } }

    func setClosed(_ conversation: String, _ closed: Bool, seen: Bool? = true) {
        guard let c = self.conversation(conversation) else { return }
        update(c.id) { $0.closed = closed ? Date() : nil; $0.seen = seen }
    }

    func markSeen(_ conversation: String) {
        guard let c = self.conversation(conversation), c.status != .working, c.seen != true else { return }
        update(c.id) { $0.seen = true }
    }

    func addCapture(_ url: URL) {
        captures.removeAll { $0 == url }
        captures.insert(url, at: 0)
        save()
    }

    func removeCapture(_ url: URL) {
        captures.removeAll { $0 == url }
        save()
    }

    // Project folders the user picked for apps that aren't localhost pages.
    var projectFolders: [String] {
        get { UserDefaults.standard.stringArray(forKey: "projectFolders") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(8)), forKey: "projectFolders") }
    }

    func rememberProject(_ folder: String) {
        projectFolders = [folder] + projectFolders.filter { $0 != folder }
    }

    /// Which project an app's comments go to (bundle id → folder, or "" for no project).
    func project(forApp bundleId: String?) -> String? {
        guard let bundleId else { return nil }
        return UserDefaults.standard.string(forKey: "appProject.\(bundleId)")
    }

    func setProject(_ folder: String?, forApp bundleId: String?) {
        guard let bundleId else { return }
        UserDefaults.standard.set(folder, forKey: "appProject.\(bundleId)")
    }
}
