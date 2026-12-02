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
            if c.status == .working { c.status = .failed; c.summary = "Tweak quit before the agent finished." }
            return c
        }
        captures = saved.captures.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func save() {
        let saved = Saved(comments: Array(comments.prefix(100)), captures: captures.prefix(20).map(\.path))
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file) }
        onChange?()
    }

    func add(_ c: Comment) {
        comments.insert(c, at: 0)
        save()
    }

    func update(_ id: String, _ change: (inout Comment) -> Void) {
        guard let i = comments.firstIndex(where: { $0.id == id }) else { return }
        change(&comments[i])
        save()
    }

    func comment(_ id: String) -> Comment? { comments.first { $0.id == id } }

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
