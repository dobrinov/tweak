import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers

enum Capture {
    static var hasAccess: Bool { CGPreflightScreenCaptureAccess() }
    static func requestAccess() { CGRequestScreenCaptureAccess() }

    static func scale(for displayID: CGDirectDisplayID) -> CGFloat {
        for s in NSScreen.screens {
            if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, n.uint32Value == displayID {
                return s.backingScaleFactor
            }
        }
        return 2
    }

    static func display(for rect: CGRect, in content: SCShareableContent) -> SCDisplay? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return content.displays.first { $0.frame.contains(center) } ?? content.displays.first
    }

    static func ownApp(in content: SCShareableContent) -> [SCRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return content.applications.filter { $0.processID == me }
    }

    /// A rectangle of the screen (Quartz coordinates), without Tweak's own windows.
    static func image(of rect: CGRect) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = display(for: rect, in: content) else { throw CaptureError.noDisplay }
        let clipped = rect.intersection(display.frame)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { throw CaptureError.empty }
        let filter = SCContentFilter(display: display, excludingApplications: ownApp(in: content), exceptingWindows: [])
        let config = SCStreamConfiguration()
        let scale = scale(for: display.displayID)
        config.sourceRect = clipped.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        config.width = Int(clipped.width * scale)
        config.height = Int(clipped.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// One window on its own, with its shadow, even if something overlaps it.
    static func image(ofWindow id: CGWindowID) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == id }) else { throw CaptureError.noWindow }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = display(for: window.frame, in: content).map { scale(for: $0.displayID) } ?? 2
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static var saveFolder: URL {
        let choice = UserDefaults.standard.string(forKey: "saveFolder") ?? "Desktop"
        let dir: FileManager.SearchPathDirectory = choice == "Downloads" ? .downloadsDirectory : .desktopDirectory
        return FileManager.default.urls(for: dir, in: .userDomainMask)[0]
    }

    static func fileName(app: String, ext: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let clean = app.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        return "Tweak \(clean.isEmpty ? "" : clean + " ")\(f.string(from: Date())).\(ext)"
    }

    static func uniqueURL(in folder: URL, name: String) -> URL {
        var url = folder.appendingPathComponent(name)
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(i).\(ext)")
            i += 1
        }
        return url
    }

    @discardableResult
    static func save(_ image: CGImage, app: String) throws -> URL {
        guard let data = png(image) else { throw CaptureError.encode }
        let url = uniqueURL(in: saveFolder, name: fileName(app: app, ext: "png"))
        try data.write(to: url)
        return url
    }

    /// The picture attached to a comment, kept where the agent may read it.
    static func saveForAgent(_ image: CGImage, id: String) -> URL? {
        guard let data = png(image) else { return nil }
        let url = Paths.shots.appendingPathComponent("\(id).png")
        return (try? data.write(to: url)) != nil ? url : nil
    }
}

enum CaptureError: LocalizedError {
    case noDisplay, empty, noWindow, encode
    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display to capture."
        case .empty: return "That area is empty."
        case .noWindow: return "That window is gone."
        case .encode: return "Couldn't encode the image."
        }
    }
}
