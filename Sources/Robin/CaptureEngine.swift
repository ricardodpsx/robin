import AppKit
import AVFoundation
import CoreImage
import ScreenCaptureKit

/// Audio: the call window's app audio (THEM) + the microphone (ME), via one SCStream.
/// Screenshots (opt-in, switchable at any time): the window ME is looking at (frontmost app, skipping
/// Robin itself) or the call window, captured once per second while enabled.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    enum ScreenshotSource: String { case active, call, off }

    var maxDimension = 1280
    private(set) var screenshotSource: ScreenshotSource = .off
    private var callWindow: SCWindow?
    var onSystemAudio: ((AVAudioPCMBuffer) -> Void)?
    var onMicAudio: ((AVAudioPCMBuffer) -> Void)?
    var onStopped: ((Error) -> Void)?

    private var stream: SCStream?
    private let audioQueue = DispatchQueue(label: "robin.capture.audio")
    private let lock = NSLock()

    private var latestImage: CGImage?
    private var latestTitle = ""
    private var latestWindowID: CGWindowID = 0
    private var frameVersion = 0              // bumps only when the picture or window visibly changes
    private var lastThumb: [UInt8] = []

    // active-window screenshots
    private var shotTask: Task<Void, Never>?
    private var scWindowCache: [CGWindowID: SCWindow] = [:]
    private var lastExternalPID: pid_t?
    private var activationObserver: NSObjectProtocol?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    static func availableWindows() async throws -> [SCWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let me = Bundle.main.bundleIdentifier
        return content.windows
            .filter { $0.windowLayer == 0 && $0.frame.width > 200 && $0.frame.height > 150 }
            .filter { $0.owningApplication?.bundleIdentifier != me }
            .sorted { ($0.owningApplication?.applicationName ?? "") < ($1.owningApplication?.applicationName ?? "") }
    }

    func start(window: SCWindow) async throws {
        await stop()

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        cfg.width = 2; cfg.height = 2           // audio-only stream; screenshots are polled separately
        cfg.minimumFrameInterval = CMTime(value: 10, timescale: 1)
        cfg.queueDepth = 3
        cfg.showsCursor = false
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 1
        cfg.captureMicrophone = true

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        callWindow = window
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        stream = s
        applyScreenshotSource()
    }

    func stop() async {
        stopShots()
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
    }

    /// Turn screenshots on/off or change their source at any time (takes effect immediately).
    func setScreenshotSource(_ source: ScreenshotSource) {
        screenshotSource = source
        if stream != nil { applyScreenshotSource() }
    }

    private func applyScreenshotSource() {
        stopShots()
        guard screenshotSource != .off else { return }
        if screenshotSource == .active { trackFrontmostApp() }
        shotTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.captureScreenshot()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func stopShots() {
        shotTask?.cancel()
        shotTask = nil
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        activationObserver = nil
        lock.withLock { latestImage = nil; lastThumb = [] }   // nothing stale is ever sent after "off"
    }

    /// Most recent screenshot as JPEG, its window title, and a version that changes only on visible change.
    func latestFrame(quality: CGFloat = 0.6) -> (jpeg: Data, version: Int, title: String)? {
        guard let (img, version, title) = lock.withLock({ latestImage.map { ($0, frameVersion, latestTitle) } }),
              let jpeg = NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: quality])
        else { return nil }
        return (jpeg, version, title)
    }

    /// Where the mouse pointer is right now inside the last captured window (0…1 from its top-left),
    /// or nil when it's outside that window or screenshots are off.
    func pointer() -> CGPoint? {
        let id = lock.withLock { latestImage == nil ? 0 : latestWindowID }
        guard id != 0, let mouse = CGEvent(source: nil)?.location,
              let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let b = CGRect(dictionaryRepresentation: dict), b.contains(mouse) else { return nil }
        return CGPoint(x: (mouse.x - b.minX) / b.width, y: (mouse.y - b.minY) / b.height)
    }

    // MARK: active window

    private func trackFrontmostApp() {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID {
            lastExternalPID = front.processIdentifier
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != self.ownPID else { return }
            self.lastExternalPID = app.processIdentifier
        }
    }

    /// Frontmost on-screen normal window of the last active (non-Robin) app.
    private func frontWindowID() -> CGWindowID? {
        guard let pid = lastExternalPID,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        for info in list {   // front-to-back order
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) > 200, (b["Height"] ?? 0) > 150,
                  let id = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            return id
        }
        return nil
    }

    private func captureScreenshot() async {
        let window: SCWindow
        switch screenshotSource {
        case .off: return
        case .call:
            guard let w = callWindow else { return }
            window = w
        case .active:
            guard let id = frontWindowID() else { return }
            if scWindowCache[id] == nil,
               let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) {
                scWindowCache = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
            }
            guard let w = scWindowCache[id] else { return }
            window = w
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let (w, h) = scaledSize(filter)
        cfg.width = w; cfg.height = h
        cfg.showsCursor = true
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg),
              screenshotSource != .off else { return }
        store(img, title: Self.describe(window), windowID: window.windowID)
    }

    private static func describe(_ w: SCWindow) -> String {
        let app = w.owningApplication?.applicationName ?? "window"
        if let t = w.title, !t.isEmpty { return "\(app) — \(t.prefix(80))" }
        return app
    }

    private func scaledSize(_ filter: SCContentFilter) -> (Int, Int) {
        let pixelW = filter.contentRect.width * CGFloat(filter.pointPixelScale)
        let pixelH = filter.contentRect.height * CGFloat(filter.pointPixelScale)
        let scale = min(1, CGFloat(maxDimension) / max(pixelW, pixelH, 1))
        return (max(2, Int(pixelW * scale)), max(2, Int(pixelH * scale)))
    }

    // MARK: change detection

    /// 32×18 grayscale thumbnail for cheap change detection.
    private static func thumbnail(_ img: CGImage) -> [UInt8] {
        let w = 32, h = 18
        var px = [UInt8](repeating: 0, count: w * h)
        px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return }
            ctx.interpolationQuality = .low
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return px
    }

    private func store(_ img: CGImage, title: String, windowID: CGWindowID) {
        let thumb = Self.thumbnail(img)
        lock.withLock {
            let changed = title != latestTitle || lastThumb.count != thumb.count ||
                zip(lastThumb, thumb).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / thumb.count > 2
            if changed { frameVersion += 1; lastThumb = thumb }
            latestImage = img
            latestTitle = title
            latestWindowID = windowID
        }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .audio:
            if let b = Self.pcmBuffer(from: sb) { onSystemAudio?(b) }
        case .microphone:
            if let b = Self.pcmBuffer(from: sb) { onMicAudio?(b) }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStopped?(error)
    }

    private static func pcmBuffer(from sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard var asbd = sb.formatDescription?.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(sb.numSamples)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buf.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames),
                                                                  into: buf.mutableAudioBufferList)
        return status == noErr ? buf : nil
    }
}
