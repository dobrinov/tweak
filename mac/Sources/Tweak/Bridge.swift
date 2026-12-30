import Foundation

/// Runs the Node bridge (bundled in the app) and talks to it over its WebSocket,
/// the same protocol the Chrome extension uses. If a bridge is already running on
/// the port (say `npm run bridge` from the repo), Tweak just connects to that one.
final class Bridge: NSObject {
    static let port = Int(ProcessInfo.processInfo.environment["TWEAK_PORT"] ?? "") ?? 47321
    /// Comments from the Mac app need the bridge to know `source: "mac"`, `folder` and screenshots.
    static let minVersion = "0.7.0"

    var onEvent: (([String: Any]) -> Void)?
    /// Connected, or connected again: time to ask what happened to the comments that are out.
    var onConnect: (() -> Void)?
    private(set) var connected = false

    private var process: Process?
    private var task: URLSessionWebSocketTask?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        // The default gives up on a task after 7 days, and for a WebSocket it does so without
        // failing `receive`: the connection just goes quiet. Tweak runs for longer than that.
        config.timeoutIntervalForResource = 10 * 365 * 24 * 3600
        return URLSession(configuration: config, delegate: nil, delegateQueue: .main)
    }()
    private var pending: [String: ([String: Any]) -> Void] = [:]
    private var nextId = 0
    private var retry: Timer?
    private var startedProcess = false
    private var watchdog: Timer?
    /// When the bridge last said something, or we last tried to connect. Time asleep doesn't count.
    private var lastHeard = ProcessInfo.processInfo.systemUptime
    /// The bridge pings every 20 seconds, so this long without a word means the connection is dead.
    var silenceLimit: TimeInterval = 50

    func start() {
        connect()
        watchdog = Timer.scheduledTimer(withTimeInterval: min(10, silenceLimit / 4), repeats: true) { [weak self] _ in self?.checkAlive() }
    }

    /// Don't rely on URLSession to say that a connection died; it doesn't always.
    private func checkAlive() {
        guard let task else { return }
        let silent = ProcessInfo.processInfo.systemUptime - lastHeard
        if silent > silenceLimit { drop("nothing heard for \(Int(silent)) s") }
        else if connected, task.state != .running { drop("the connection ended: \(task.error?.localizedDescription ?? "no reason given")") }
    }

    /// Gives up on this connection and makes a new one.
    private func drop(_ why: String) {
        NSLog("Tweak: reconnecting to the bridge (\(why))")
        let old = task
        task = nil          // so its late callbacks are ignored
        old?.cancel()
        disconnected()
    }

    private func disconnected() {
        connected = false
        let waiting = pending
        pending = [:]
        for (_, cb) in waiting { cb(Self.lost) }
        launchIfNeeded()
        scheduleRetry()
    }

    /// The reply when the connection failed rather than the bridge refusing: it may work next time.
    private static let lost: [String: Any] = ["type": "error", "message": "Tweak's agent bridge isn't answering.", "lost": true]

    func stop() {
        process?.terminate()
    }

    // MARK: connection

    private func connect() {
        task?.cancel()
        let t = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(Self.port)")!)
        task = t
        lastHeard = ProcessInfo.processInfo.systemUptime
        t.resume()
        receive(t)
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, t === self.task else { return }
            switch result {
            case .success(let message):
                self.lastHeard = ProcessInfo.processInfo.systemUptime
                self.connected = true
                if case .string(let text) = message,
                   let data = text.data(using: .utf8),
                   let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    self.handle(msg)
                }
                self.receive(t)
            case .failure:
                self.task = nil
                self.disconnected()
            }
        }
    }

    private func scheduleRetry() {
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: startedProcess ? 1.0 : 2.0, repeats: false) { [weak self] _ in self?.connect() }
    }

    private func handle(_ msg: [String: Any]) {
        let type = msg["type"] as? String ?? ""
        if type == "ping" { send(["type": "pong"]); return }
        if type == "hello", replaceIfStale(msg) { return }
        if type == "hello", let v = msg["version"] as? String, v.compare(Self.minVersion, options: .numeric) == .orderedAscending {
            onEvent?(["type": "bridgeError", "message": "An older Tweak bridge (\(v)) is running on port \(Self.port), probably `npm run bridge` in a terminal. Stop it and Tweak starts its own."])
        }
        if let replyTo = msg["replyTo"] as? String, let cb = pending.removeValue(forKey: replyTo) {
            cb(msg)
            return
        }
        onEvent?(msg)
        if type == "hello" { onConnect?() }
    }

    /// A bridge running from this app's own bundle that started before the bundle's files
    /// were last written is left over from an older build: stop it and start ours.
    private func replaceIfStale(_ hello: [String: Any]) -> Bool {
        guard !startedProcess, let pid = hello["pid"] as? Int32 ?? (hello["pid"] as? Int).map(Int32.init),
              let dir = hello["dir"] as? String, let started = hello["started"] as? Double,
              let ours = Bundle.main.resourceURL?.appendingPathComponent("bridge").path,
              URL(fileURLWithPath: dir).standardizedFileURL.path == URL(fileURLWithPath: ours).standardizedFileURL.path else { return false }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: ours)) ?? []
        let newest = files.compactMap { (try? FileManager.default.attributesOfItem(atPath: ours + "/" + $0))?[.modificationDate] as? Date }.max()
        guard let newest, newest.timeIntervalSince1970 * 1000 > started else { return false }
        NSLog("Tweak: stopping a bridge from an older build (pid \(pid))")
        kill(pid, SIGTERM)
        task?.cancel()
        connected = false
        return true
    }

    /// With a `timeout`, no answer in time means the connection is dead: the reply is an error
    /// marked `lost`, and Tweak reconnects.
    func send(_ msg: [String: Any], timeout: TimeInterval? = nil, reply: (([String: Any]) -> Void)? = nil) {
        var m = msg
        if let reply {
            nextId += 1
            let id = "mac-\(nextId)"
            m["id"] = id
            pending[id] = reply
        }
        guard connected, let data = try? JSONSerialization.data(withJSONObject: m), let text = String(data: data, encoding: .utf8) else {
            if let id = m["id"] as? String { pending.removeValue(forKey: id) }
            reply?(Self.lost)
            return
        }
        if let timeout, let id = m["id"] as? String {
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.pending[id] != nil else { return }
                self.drop("no answer to \(msg["type"] as? String ?? "a message") in \(Int(timeout)) s")
            }
        }
        task?.send(.string(text)) { _ in }
    }

    // MARK: the bundled bridge process

    private func launchIfNeeded() {
        if startedProcess { return }
        guard let bridgeDir = Bundle.main.resourceURL?.appendingPathComponent("bridge"),
              FileManager.default.fileExists(atPath: bridgeDir.appendingPathComponent("cli.js").path) else {
            NSLog("Tweak: no bundled bridge; waiting for one on port \(Self.port)")
            startedProcess = true
            return
        }
        startedProcess = true
        let env = Shell.loginEnvironment()
        guard let node = Shell.which("node", path: env["PATH"] ?? "") else {
            NSLog("Tweak: node not found on PATH")
            onEvent?(["type": "bridgeError", "message": "Node.js wasn't found. Install it (brew install node) and reopen Tweak."])
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = [bridgeDir.appendingPathComponent("cli.js").path, "connect"]
        var environment = env
        environment["TWEAK_WATCH"] = "0"
        environment["TWEAK_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        p.environment = environment
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let log = Paths.logs.appendingPathComponent("bridge.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: log) {
            p.standardOutput = handle
            p.standardError = handle
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.startedProcess = false }
        }
        do {
            try p.run()
            process = p
        } catch {
            NSLog("Tweak: could not start the bridge: \(error)")
        }
    }
}

enum Shell {
    private static var cached: [String: String]?

    /// GUI apps get a bare PATH; ask the login shell for the real one so `node` and `claude` are found.
    static func loginEnvironment() -> [String: String] {
        if let cached { return cached }
        var env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-l", "-c", "printf %s \"$PATH\""]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if let path = String(data: data, encoding: .utf8), !path.isEmpty { env["PATH"] = path }
        }
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin", "\(NSHomeDirectory())/.claude/local"]
        let current = (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        env["PATH"] = (current + extra.filter { !current.contains($0) }).joined(separator: ":")
        cached = env
        return env
    }

    static func which(_ name: String, path: String) -> String? {
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

enum Paths {
    static let support: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Tweak")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let shots: URL = {
        let u = support.appendingPathComponent("shots")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let logs: URL = {
        let u = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Tweak")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
}
