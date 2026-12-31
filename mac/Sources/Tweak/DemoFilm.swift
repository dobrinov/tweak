import AppKit
import AVFoundation
import UniformTypeIdentifiers
import WebKit

/// Films a demo's playback, as a video or a GIF to paste where a web page can't go.
/// The prototype plays in a web view nobody sees, on a clock this moves one frame at a
/// time, so the film is smooth however long a frame takes to draw.
@MainActor
final class DemoFilm: NSObject, WKNavigationDelegate {
    enum Kind {
        case video, gif
        var ext: String { self == .video ? "mp4" : "gif" }
        var name: String { self == .video ? "video" : "GIF" }
    }

    struct Failed: LocalizedError {
        let errorDescription: String?
        init(_ why: String) { errorDescription = why }
    }

    private static let fps = 30
    private static let longest = 5 * 60          // seconds
    private static let videoWidth: CGFloat = 1920
    private var view: WKWebView!
    private var window: NSWindow!
    private var loaded: CheckedContinuation<Void, Error>?

    /// Films `page` into `folder`. `progress` goes from 0 to 1.
    static func make(_ kind: Kind, of page: URL, in folder: URL, progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        let film = DemoFilm()
        defer { film.window?.orderOut(nil) }
        let to = Capture.uniqueURL(in: folder, name: page.deletingPathExtension().lastPathComponent + "." + kind.ext)
        do {
            try await film.shoot(kind, page, to, progress)
            return to
        } catch {
            try? FileManager.default.removeItem(at: to)
            throw error
        }
    }

    private func shoot(_ kind: Kind, _ page: URL, _ to: URL, _ progress: (Double) -> Void) async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: Self.clock, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        view.navigationDelegate = self
        // Web views only draw in a window. This one can't be seen or clicked.
        window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.contentView = view
        window.orderBack(nil)
        try await withCheckedThrowingContinuation { c in
            loaded = c
            view.loadFileURL(page, allowingReadAccessTo: page)
        }

        // The frame takes the shape of what's in the demo.
        guard let about = try await js("return film.prepare()") as? [String: Any], let steps = about["steps"] as? Int,
              let w = about["width"] as? Double, let h = about["height"] as? Double else { throw Failed("That file isn't a Tweak demo.") }
        guard steps > 0 else { throw Failed("This demo has no steps to play.") }
        let gifWidth = CGFloat(UserDefaults.standard.integer(forKey: "gifWidth").nonZero ?? 800)
        let width = kind == .video ? (w >= h ? Self.videoWidth : Self.videoWidth * w / h * 0.75) : min(gifWidth, w)
        let size = CGSize(width: (width / 2).rounded() * 2, height: (width * h / w / 2).rounded() * 2)
        // Zoomed rather than enlarged: text stays sharp on any display.
        window.setContentSize(size)
        view.frame = NSRect(origin: .zero, size: size)
        view.pageZoom = size.width / w
        try await js("await film.settle()")

        let out: FilmWriter = kind == .video ? try VideoWriter(to: to, size: size) : try GIFWriter(to: to, size: size)
        // GIF players and chat apps choke on many frames, so a GIF gets fewer.
        let gifFPS = max(5, min(15, UserDefaults.standard.integer(forKey: "gifFPS").nonZero ?? 15))
        let every = kind == .video ? 1 : Self.fps / gifFPS
        let snap = WKSnapshotConfiguration()
        snap.snapshotWidth = NSNumber(value: Double(size.width / (window.backingScaleFactor)))
        snap.afterScreenUpdates = true

        var frame = 0, dirty = true, ending: Int?
        let hold = Self.fps * 3 / 2
        while true {
            try Task.checkCancellation()
            if frame % every == 0 {
                if dirty {
                    try out.add(try await picture(snap), at: Double(frame) / Double(Self.fps))
                    dirty = false
                }
                try await out.keepUp(until: Double(frame) / Double(Self.fps))
            }
            if let e = ending, frame >= e { break }
            guard frame < Self.longest * Self.fps else { throw Failed("This demo plays for more than five minutes.") }
            if frame == Self.fps * 2 / 3 { try await js("film.play()") }
            guard let r = try await js("return await film.tick(\(1000.0 / Double(Self.fps)))") as? [String: Any] else { throw Failed("The demo stopped playing.") }
            dirty = dirty || r["changed"] as? Bool == true
            if r["ended"] as? Bool == true, ending == nil { ending = frame + hold }
            frame += 1
            if frame % 10 == 0 { progress(min(0.98, (r["step"] as? Double ?? 0) / Double(steps))) }
        }
        try await out.finish(at: Double(frame) / Double(Self.fps))
        progress(1)
    }

    private func picture(_ c: WKSnapshotConfiguration) async throws -> CGImage {
        let img = try await view.takeSnapshot(configuration: c)
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw CaptureError.encode }
        return cg
    }

    @discardableResult
    private func js(_ code: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Any?, Error>) in
            view.callAsyncJavaScript(code, arguments: [:], in: nil, in: .page) { r in
                switch r {
                case .success(let v): c.resume(returning: v is NSNull ? nil : v)
                case .failure(let e): c.resume(throwing: e)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loaded?.resume(throwing: error); loaded = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loaded?.resume(throwing: error); loaded = nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loaded?.resume(throwing: Failed("The page stopped.")); loaded = nil }
    /// Only the demo itself.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.isFileURL == true ? .allow : .cancel)
    }

    /// Runs before the player's own code: timers, animation frames, CSS animations and smooth
    /// scrolling all follow `film.tick`, never the real time.
    private static let clock = """
    (() => {
      let now = 0, id = 0;
      const timers = new Map(), frames = new Map(), running = new Map(), scrolls = new Map();
      window.setTimeout = (fn, ms = 0, ...args) => { timers.set(++id, { at: now + Math.max(0, +ms || 0), fn, args }); return id; };
      window.clearTimeout = (i) => { timers.delete(i); };
      window.requestAnimationFrame = (fn) => { frames.set(++id, fn); return id; };
      window.cancelAnimationFrame = (i) => { frames.delete(i); };
      performance.now = () => now;
      const media = window.matchMedia.bind(window);
      window.matchMedia = (q) => (/reduced-motion/.test(q) ? { matches: false, addEventListener() {}, removeEventListener() {} } : media(q));
      const jump = Element.prototype.scrollTo;
      Element.prototype.scrollTo = function (o, y) {
        if (typeof o !== "object" || o.behavior !== "smooth") return jump.apply(this, arguments);
        scrolls.set(this, { from: this.scrollTop, to: o.top ?? this.scrollTop, t: 0 });
      };
      // Lets promises run. Real timers are slow in a page nobody sees; messages aren't.
      const breathe = () => new Promise((r) => { const c = new MessageChannel(); c.port1.onmessage = () => { c.port1.close(); r(); }; c.port2.postMessage(0); });
      const roots = () => [document, ...[...document.querySelectorAll("*")].map((e) => e.shadowRoot).filter(Boolean)];
      const animate = (ms) => {
        const live = new Set(roots().flatMap((r) => r.getAnimations()));
        for (const a of running.keys()) if (!live.has(a)) running.delete(a);
        for (const a of live) {
          const t = running.has(a) ? running.get(a) + ms : 0;
          running.set(a, t);
          if (t >= a.effect.getComputedTiming().endTime) { a.finish(); running.delete(a); }
          else { a.pause(); a.currentTime = t; }
        }
        return live.size > 0;
      };
      const $ = (s) => document.querySelector(s);
      window.film = {
        prepare() {
          if (!$("#startPlay") || !$("#devices")) return null;
          const css = document.createElement("style");
          css.textContent = `.bar, .overlay, #help, #panel, .tip { display: none !important; } body { grid-template-rows: 1fr auto !important; cursor: none; }
            .dock { padding: 10px 18px 12px !important; } #caption { font-size: 18px !important; } #caption small { font-size: 14px !important; }`;
          document.head.append(css);
          // Demos made before 0.10: their first screen vanished instead of fading.
          for (const r of roots().slice(1)) { const s = document.createElement("style"); s.textContent = ".tw-layer.leave{transition:opacity .25s ease}"; r.append(s); }
          for (const s of document.styleSheets) for (let i = s.cssRules.length - 1; i >= 0; i--) if (/reduced-motion/.test(s.cssRules[i].conditionText || "")) s.deleteRule(i);
          const d = [...document.querySelectorAll(".device")].map((e) => [parseFloat(e.style.width), parseFloat(e.style.height), e.classList.contains("mobile")]);
          const many = d.length > 1, w = d.reduce((a, [x, , m]) => a + x * (many && m ? 1.25 : 1), 0) + 28 * (d.length - 1), h = Math.max(...d.map(([, y, m]) => y * (many && m ? 1.25 : 1)));
          const steps = document.querySelectorAll(".tick").length, dock = 66;
          const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
          return w >= h ? { steps, width: 1280, height: Math.round(clamp((1256 * h) / w + 24 + dock, 600, 960)) }
                        : { steps, width: Math.round(clamp((870 * w) / h + 60, 560, 960)), height: 960 };
        },
        async settle() { window.dispatchEvent(new Event("resize")); await document.fonts.ready; await Promise.all([...document.images].map((i) => i.decode().catch(() => {}))); await film.tick(0); await film.tick(1000); },
        play() { $("#startPlay").click(); },
        async tick(ms) {
          now += ms;
          let changed = false;
          for (let n = 0; n < 200; n++) {
            const due = [...timers].filter(([, t]) => t.at <= now).sort((a, b) => a[1].at - b[1].at)[0];
            if (!due) break;
            timers.delete(due[0]);
            changed = true;
            due[1].fn(...due[1].args);
            await breathe();
          }
          const go = [...frames.values()];
          frames.clear();
          for (const fn of go) { changed = true; fn(now); }
          if (go.length) await breathe();
          for (const [el, s] of scrolls) {
            s.t = Math.min(1, s.t + ms / 240);
            jump.call(el, { top: s.from + (s.to - s.from) * s.t * (2 - s.t) });
            if (s.t >= 1) scrolls.delete(el);
            changed = true;
          }
          if (animate(ms)) changed = true;
          return { changed, ended: !$("#end").hidden, step: document.querySelectorAll(".tick.done").length };
        },
      };
    })();
    """
}

/// Takes the frames that differ from the one before, each with its time in the film.
private protocol FilmWriter {
    func add(_ image: CGImage, at time: Double) throws
    /// The last picture is still showing at this time.
    func keepUp(until time: Double) async throws
    func finish(at end: Double) async throws
}

private final class VideoWriter: FilmWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let size: CGSize
    private var buffer: CVPixelBuffer?

    init(to url: URL, size: CGSize) throws {
        self.size = size
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 5_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CaptureError.encode }
        writer.startSession(atSourceTime: .zero)
    }

    func add(_ image: CGImage, at time: Double) throws {
        var b: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b) == kCVReturnSuccess, let b else { throw CaptureError.encode }
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(b), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw CaptureError.encode }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(origin: .zero, size: size))
        buffer = b
    }

    func keepUp(until time: Double) async throws {
        guard let buffer else { return }
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? CaptureError.encode }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        guard adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)) else { throw writer.error ?? CaptureError.encode }
    }

    func finish(at end: Double) async throws {
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CaptureError.encode }
    }
}

/// Frames wait on disk until their durations are known.
private final class GIFWriter: FilmWriter {
    private let url: URL
    private let size: CGSize
    private let folder: URL
    private var frames: [(URL, Double)] = []

    init(to url: URL, size: CGSize) throws {
        self.url = url
        self.size = size
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tweak-film-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func add(_ image: CGImage, at time: Double) throws {
        guard let data = Capture.png(DemoRecorder.shrink(image, maxWidth: Int(size.width))) else { throw CaptureError.encode }
        let f = folder.appendingPathComponent("\(frames.count).png")
        try data.write(to: f)
        frames.append((f, time))
    }

    func keepUp(until time: Double) async throws {}

    func finish(at end: Double) async throws {
        let frames = frames, url = url
        try await Task.detached {
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else { throw CaptureError.encode }
            CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for (i, f) in frames.enumerated() {
                guard let src = CGImageSourceCreateWithURL(f.0 as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
                // GIFs count in hundredths: round the times, not the gaps, so it doesn't drift.
                let next = i + 1 < frames.count ? frames[i + 1].1 : end
                let delay = max(2, (next * 100).rounded() - (f.1 * 100).rounded()) / 100
                CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay, kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
            }
            guard CGImageDestinationFinalize(dest) else { throw CaptureError.encode }
        }.value
    }
}
