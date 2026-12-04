import AppKit
import CoreImage
import ScreenCaptureKit
import UniformTypeIdentifiers
import Carbon.HIToolbox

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
    private var clicks: [(point: CGPoint, time: Double, right: Bool)] = []
    private var pressed: CGPoint?            // the left button is down here (a drag shows as a trail)
    private var keys = KeyCast()
    private var monitors: [Any] = []
    private var lastRaw: CGImage?            // the last frame from the screen, to redraw overlays on
    private var lastFrameTime: Double = 0
    private var overlayShown = false         // the last frame written had an overlay on it
    private var ticker: DispatchSourceTimer?
    private var mouse: DispatchSourceTimer?
    private var wasLeft = false, wasRight = false
    private var outSize = CGSize.zero
    private var started = Date()
    private var tick: Timer?
    private var stopping = false
    private var border: NSWindow?
    private var hud: RecordingHUD?

    static let maxSeconds: TimeInterval = 60

    var fps: Int { max(5, min(30, UserDefaults.standard.integer(forKey: "gifFPS").nonZero ?? 15)) }
    var maxWidth: Int { UserDefaults.standard.integer(forKey: "gifWidth").nonZero ?? 800 }

    /// Both on unless turned off in Settings.
    static var showClicks: Bool { UserDefaults.standard.object(forKey: "gifShowClicks") as? Bool ?? true }
    static var showKeys: Bool { UserDefaults.standard.object(forKey: "gifShowKeys") as? Bool ?? true }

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

        watchInput()
        tick = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = Date().timeIntervalSince(self.started)
            self.hud?.update(elapsed)
            self.onTick?(elapsed)
            if elapsed >= Recorder.maxSeconds { self.stop() }
        }
    }

    /// Clicks and drags (read straight from the mouse, which needs no event delivery or
    /// permission), and key presses from every app (global) and from Tweak itself (local).
    private func watchInput() {
        if Recorder.showClicks { watchMouse() }
        if Recorder.showKeys {
            let handle: (NSEvent) -> Void = { [weak self] e in
                guard let self else { return }
                let t = CACurrentMediaTime()
                let code = e.keyCode, flags = e.modifierFlags, chars = e.characters, plain = e.charactersIgnoringModifiers
                self.queue.async {
                    self.keys.add(code: code, flags: flags, characters: chars, plain: plain, at: t)
                    self.redrawNow(t)
                }
            }
            if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handle) { monitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { handle($0); return $0 }) { monitors.append(m) }
        }

        // The screen only sends a frame when it changes, so keep frames coming while an
        // overlay is showing, fading or has just gone.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = 1.0 / Double(fps)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if self.hasOverlay(now) || self.overlayShown, now - self.lastFrameTime >= interval * 0.9 { self.redrawNow(now) }
        }
        timer.resume()
        ticker = timer
    }

    /// Looks at the mouse buttons 120 times a second: a press is a click ring, a held left
    /// button a dot that follows the pointer. Mouse event monitors miss clicks in other apps
    /// while Tweak isn't active, so they aren't used for this.
    private func watchMouse() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 120)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopping, let p = CGEvent(source: nil)?.location else { return }
            let left = CGEventSource.buttonState(.combinedSessionState, button: .left)
            let right = CGEventSource.buttonState(.combinedSessionState, button: .right)
            let t = CACurrentMediaTime()
            var changed = false
            if left && !self.wasLeft { self.clicks.append((p, t, false)); changed = true }
            if right && !self.wasRight { self.clicks.append((p, t, true)); changed = true }
            // A drag just moves the dot: the frame timer redraws it while it shows.
            if left { self.pressed = p }
            if !left, self.pressed != nil { self.pressed = nil; changed = true }
            self.wasLeft = left
            self.wasRight = right
            if changed { self.redrawNow(t) }
        }
        timer.resume()
        mouse = timer
    }

    /// Writes the last screen frame again with the overlays as they are now (on `queue`).
    private func redrawNow(_ now: Double) {
        guard !stopping, let raw = lastRaw else { return }
        write(raw, now: now)
    }

    private func hasOverlay(_ now: Double) -> Bool {
        pressed != nil || clicks.contains { now - $0.time < 0.6 } || keys.visible(at: now)
    }

    private func hideChrome() {
        tick?.invalidate()
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        queue.async { self.ticker?.cancel(); self.ticker = nil; self.mouse?.cancel(); self.mouse = nil }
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
        lastRaw = image
        write(image, now: now)
    }

    private func write(_ image: CGImage, now: Double) {
        let overlay = hasOverlay(now)
        let drawn = overlay ? (drawOverlays(on: image, now: now) ?? image) : image
        overlayShown = overlay
        lastFrameTime = now
        let url = folder.appendingPathComponent(String(format: "%05d.png", frames.count))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, drawn, nil)
        if CGImageDestinationFinalize(dest) { frames.append((url, now - (startTime ?? now))) }
    }

    /// Drawn into the frame itself: a ring for each click (orange, or blue for a right
    /// click) for half a second, a dot while the button is held, and the keys pressed.
    private func drawOverlays(on image: CGImage, now: Double) -> CGImage? {
        clicks.removeAll { now - $0.time > 0.6 }
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        let h = CGFloat(image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: h))
        let sx = CGFloat(image.width) / rect.width, sy = h / rect.height
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - rect.minX) * sx, y: h - (p.y - rect.minY) * sy) }

        if let p = pressed {
            let c = local(p), r = 9 * sx
            ctx.setFillColor(Theme.accent.withAlphaComponent(0.35).cgColor)
            ctx.setStrokeColor(Theme.accent.cgColor)
            ctx.setLineWidth(2 * sx)
            let dot = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            ctx.fillEllipse(in: dot)
            ctx.strokeEllipse(in: dot)
        }
        for c in clicks {
            let age = CGFloat((now - c.time) / 0.6)
            let p = local(c.point)
            let r = (14 + 16 * age) * sx
            let color = c.right ? NSColor.systemBlue : Theme.accent
            ctx.setStrokeColor(color.withAlphaComponent(1 - age * 0.8).cgColor)
            ctx.setFillColor(color.withAlphaComponent(0.18 * (1 - age)).cgColor)
            ctx.setLineWidth(3 * sx)
            let circle = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
            ctx.fillEllipse(in: circle)
            ctx.strokeEllipse(in: circle)
        }
        if let (text, alpha) = keys.current(at: now) { drawKeys(text, alpha: alpha, in: ctx, width: CGFloat(image.width), scale: sx) }
        return ctx.makeImage()
    }

    /// A dark pill near the bottom of the frame, like a keycast.
    private func drawKeys(_ text: String, alpha: CGFloat, in ctx: CGContext, width: CGFloat, scale: CGFloat) {
        let size = max(12, min(22, 18 * scale))
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .semibold),
                                                    .foregroundColor: NSColor.white.withAlphaComponent(alpha)]
        let str = NSAttributedString(string: text, attributes: attrs)
        let ts = str.size()
        let padX = size * 0.8, padY = size * 0.45
        let box = CGRect(x: (width - ts.width) / 2 - padX, y: size * 1.2, width: ts.width + padX * 2, height: ts.height + padY * 2)
        let g = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = g
        NSColor(white: 0.08, alpha: 0.82 * alpha).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2.6, yRadius: box.height / 2.6).fill()
        str.draw(at: CGPoint(x: box.minX + padX, y: box.minY + padY))
        NSGraphicsContext.restoreGraphicsState()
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
    /// Never key, so a click on Stop goes straight to it whatever app is active.
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private let panel: Panel
    private let time = NSTextField(labelWithString: "0:00.0")

    init(below area: NSRect, onStop: @escaping () -> Void) {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 44), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        // Above the red border and anything else floating, like the Record bar before it.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.ignoresMouseEvents = false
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
        // A Pill, not an NSButton: it acts on mouse up itself, with no tracking loop that a
        // panel in an inactive app can lose.
        let stop = Pill("Stop", style: .primary, symbol: "stop.fill", size: .small, onClick: onStop)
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

/// What the keycast in a recording says: typing runs together ("hello"), shortcuts and
/// special keys show as symbols ("⌘S", "⇥", "↵"). It fades a moment after the last key.
struct KeyCast {
    private(set) var text = ""
    private var last: Double = -10
    private var typing = false

    static let hold = 1.4, fade = 0.4

    mutating func add(code: UInt16, flags: NSEvent.ModifierFlags, characters: String?, plain: String?, at t: Double) {
        let mods = flags.intersection([.command, .option, .control])
        let special = KeyCast.special[Int(code)]
        let fresh = t - last > KeyCast.hold
        if mods.isEmpty, special == nil, let c = characters, !c.isEmpty, c.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            // Ordinary typing (⇧ included, it's in the characters already).
            // A space on its own would be invisible.
            text = typing && !fresh ? text + c : (c == " " ? "␣" : c)
            typing = true
        } else {
            var s = ""
            if flags.contains(.control) { s += "⌃" }
            if flags.contains(.option) { s += "⌥" }
            if flags.contains(.shift) && (special != nil || !mods.isEmpty) { s += "⇧" }
            if flags.contains(.command) { s += "⌘" }
            s += special ?? (Int(code) == kVK_Space ? "Space" : plain?.uppercased() ?? Shortcut.keyName(UInt32(code)))
            // A run of the same kind of key reads better side by side: ⌘C ⌘V, ↓↓↓.
            text = fresh || typing ? s : text + (special != nil && mods.isEmpty ? "" : " ") + s
            typing = false
        }
        if text.count > 28 { text = "…" + text.suffix(27) }
        last = t
    }

    func visible(at t: Double) -> Bool { !text.isEmpty && t - last < KeyCast.hold + KeyCast.fade }

    func current(at t: Double) -> (String, CGFloat)? {
        guard visible(at: t) else { return nil }
        let age = t - last
        let alpha = age <= KeyCast.hold ? 1 : CGFloat(1 - (age - KeyCast.hold) / KeyCast.fade)
        return (text, alpha)
    }

    private static let special: [Int: String] = [
        kVK_Return: "↵", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "esc", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]
}

extension Recorder {
    /// TWEAK_PREVIEW: a frame with a click, a held button and the keycast drawn on it.
    static func renderPreview(to folder: String) {
        let r = Recorder(rect: CGRect(x: 0, y: 0, width: 700, height: 450), app: "Preview")
        guard let ctx = CGContext(data: nil, width: 700, height: 450, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
        ctx.setFillColor(NSColor(white: 0.93, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 700, height: 450))
        guard let blank = ctx.makeImage() else { return }
        let now = 100.0
        r.clicks = [(CGPoint(x: 200, y: 150), now - 0.15, false), (CGPoint(x: 520, y: 120), now - 0.3, true)]
        r.pressed = CGPoint(x: 360, y: 260)
        for (code, flags, chars) in [(kVK_ANSI_H, NSEvent.ModifierFlags(), "h"), (kVK_ANSI_I, [], "i"), (kVK_Space, [], " "), (kVK_ANSI_T, [], "t")] {
            r.keys.add(code: UInt16(code), flags: flags, characters: chars, plain: chars, at: now - 0.5)
        }
        r.keys.add(code: UInt16(kVK_ANSI_S), flags: .command, characters: "s", plain: "s", at: now - 0.2)
        r.keys.add(code: UInt16(kVK_ANSI_Z), flags: [.command, .shift], characters: "z", plain: "z", at: now - 0.1)
        for (name, image) in [("recording-overlays", r.drawOverlays(on: blank, now: now))] {
            guard let image, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: folder).appendingPathComponent("\(name).png") as CFURL,
                                                                         UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
    }
}
