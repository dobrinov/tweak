import AppKit
import CoreImage
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Records a part of the screen to a GIF. Frames go to a temp folder as PNGs while
/// recording (ScreenCaptureKit only sends a frame when something changed, so each
/// keeps its own duration), and are put together into the GIF when you stop.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    static var current: Recorder?

    let rect: CGRect          // Quartz, global
    let app: String
    var onTick: ((TimeInterval) -> Void)?
    var onFinish: ((Result<URL, Error>) -> Void)?

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "tweak.recorder")
    private let ci = CIContext()
    private let folder: URL
    private var frames: [(url: URL, time: Double)] = []
    private var startTime: Double?
    private var clicks: [(point: CGPoint, time: Double)] = []
    private var clickMonitor: Any?
    private var outSize = CGSize.zero
    private var started = Date()
    private var tick: Timer?
    private var stopping = false
    private var border: NSWindow?
    private var hud: RecordingHUD?

    static let maxSeconds: TimeInterval = 60

    var fps: Int { max(5, min(30, UserDefaults.standard.integer(forKey: "gifFPS").nonZero ?? 15)) }
    var maxWidth: Int { UserDefaults.standard.integer(forKey: "gifWidth").nonZero ?? 800 }

    init(rect: CGRect, app: String) {
        self.rect = rect.integral
        self.app = app
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tweak-rec-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = Capture.display(for: rect, in: content) else { throw CaptureError.noDisplay }
        let clipped = rect.intersection(display.frame)
        guard !clipped.isNull, clipped.width >= 8, clipped.height >= 8 else { throw CaptureError.empty }
        let scale = Capture.scale(for: display.displayID)
        let pixelWidth = clipped.width * scale
        let w = min(pixelWidth, CGFloat(maxWidth))
        outSize = CGSize(width: (w / 2).rounded() * 2, height: ((w * clipped.height / clipped.width) / 2).rounded() * 2)

        let filter = SCContentFilter(display: display, excludingApplications: Capture.ownApp(in: content), exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = clipped.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        config.width = Int(outSize.width)
        config.height = Int(outSize.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 6
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        await MainActor.run { self.showChrome() }
    }

    // MARK: on screen while recording

    private func showChrome() {
        started = Date()
        let frame = Geometry.cocoa(rect).insetBy(dx: -3, dy: -3)
        let b = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        b.isOpaque = false
        b.backgroundColor = .clear
        b.ignoresMouseEvents = true
        b.level = .statusBar
        b.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        b.hasShadow = false
        b.contentView = BorderView()
        b.orderFrontRegardless()
        border = b

        let h = RecordingHUD(below: frame) { [weak self] in self?.stop() }
        hud = h

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            guard let self else { return }
            let p = Geometry.quartz(NSEvent.mouseLocation)
            let t = CACurrentMediaTime()
            self.queue.async { self.clicks.append((p, t)) }
            _ = e
        }
        tick = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = Date().timeIntervalSince(self.started)
            self.hud?.update(elapsed)
            self.onTick?(elapsed)
            if elapsed >= Recorder.maxSeconds { self.stop() }
        }
    }

    private func hideChrome() {
        tick?.invalidate()
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        border?.orderOut(nil)
        hud?.close()
    }

    // MARK: frames

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopping, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sb) else { return }
        let now = CACurrentMediaTime()
        if startTime == nil { startTime = now }
        guard let image = ci.createCGImage(CIImage(cvPixelBuffer: pixels), from: CGRect(origin: .zero, size: outSize)) else { return }
        let drawn = drawClicks(on: image, now: now) ?? image
        let url = folder.appendingPathComponent(String(format: "%05d.png", frames.count))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, drawn, nil)
        if CGImageDestinationFinalize(dest) { frames.append((url, now - (startTime ?? now))) }
    }

    /// Clicks show as a ring for half a second, drawn into the frame itself.
    private func drawClicks(on image: CGImage, now: Double) -> CGImage? {
        clicks.removeAll { now - $0.time > 0.6 }
        guard !clicks.isEmpty,
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let sx = CGFloat(image.width) / rect.width, sy = CGFloat(image.height) / rect.height
        for c in clicks {
            let age = CGFloat((now - c.time) / 0.6)
            let x = (c.point.x - rect.minX) * sx
            let y = CGFloat(image.height) - (c.point.y - rect.minY) * sy
            let r = (14 + 16 * age) * sx
            ctx.setStrokeColor(Theme.accent.withAlphaComponent(1 - age * 0.8).cgColor)
            ctx.setFillColor(Theme.accent.withAlphaComponent(0.18 * (1 - age)).cgColor)
            ctx.setLineWidth(3 * sx)
            let circle = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
            ctx.fillEllipse(in: circle)
            ctx.strokeEllipse(in: circle)
        }
        return ctx.makeImage()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopping else { return }
            self.hideChrome()
            Recorder.current = nil
            self.onFinish?(.failure(error))
        }
    }

    // MARK: stop and build the GIF

    func stop() {
        guard !stopping else { return }
        stopping = true
        let total = Date().timeIntervalSince(started)
        hideChrome()
        Recorder.current = nil
        let s = stream
        Task {
            try? await s?.stopCapture()
            self.queue.async {
                let result = self.writeGIF(total: total)
                try? FileManager.default.removeItem(at: self.folder)
                DispatchQueue.main.async { self.onFinish?(result) }
            }
        }
    }

    private func writeGIF(total: Double) -> Result<URL, Error> {
        guard !frames.isEmpty else { return .failure(RecordError.noFrames) }
        let url = Capture.uniqueURL(in: Capture.saveFolder, name: Capture.fileName(app: app, ext: "gif"))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else {
            return .failure(CaptureError.encode)
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for (i, f) in frames.enumerated() {
            guard let src = CGImageSourceCreateWithURL(f.url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
            let next = i + 1 < frames.count ? frames[i + 1].time : max(total, f.time + 0.1)
            let delay = max(0.02, next - f.time)
            CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay, kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        return CGImageDestinationFinalize(dest) ? .success(url) : .failure(CaptureError.encode)
    }
}

enum RecordError: LocalizedError {
    case noFrames
    var errorDescription: String? { "Nothing was recorded." }
}

extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}

final class BorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setStroke()
        let p = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        p.lineWidth = 3
        p.stroke()
    }
}

/// Timer and Stop button under the recorded area.
final class RecordingHUD {
    private let panel: NSPanel
    private let time = NSTextField(labelWithString: "0:00.0")

    init(below area: NSRect, onStop: @escaping () -> Void) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 44), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.cornerRadius = 5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 10).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 10).isActive = true
        time.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        time.textColor = .white
        let hint = NSTextField(labelWithString: Hotkeys.shared.shortcut(for: .record)?.display ?? "")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = NSColor(white: 0.7, alpha: 1)
        let stop = ActionButton(title: "Stop", handler: onStop)
        stop.bezelColor = .systemRed
        stop.controlSize = .regular
        let row = NSStackView(views: [dot, time, hint, stop])
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.backgroundColor = Theme.ink.withAlphaComponent(0.95).cgColor
        bg.layer?.cornerRadius = 22
        bg.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bg.leadingAnchor), row.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            row.topAnchor.constraint(equalTo: bg.topAnchor), row.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])
        panel.contentView = bg
        let size = bg.fittingSize
        panel.setContentSize(NSSize(width: size.width, height: 44))
        let screen = NSScreen.screens.first { $0.frame.intersects(area) } ?? NSScreen.main!
        var origin = NSPoint(x: area.midX - size.width / 2, y: area.minY - 56)
        if origin.y < screen.visibleFrame.minY + 8 { origin.y = area.minY + 16 }  // area reaches the bottom: sit inside it
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    func update(_ t: TimeInterval) {
        time.stringValue = String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
    }

    func close() { panel.orderOut(nil) }
}
