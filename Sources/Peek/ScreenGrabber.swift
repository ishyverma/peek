import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// A downscaled screenshot plus what's needed to map image pixels back to
/// real screen points (for the pointer).
struct Shot: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
    let screenFrame: CGRect   // AppKit coordinates, bottom-left origin
    /// Front app, window and on-screen controls, read through Accessibility.
    var context = ""
    /// Names visible on screen (buttons, accounts, titles), to help speech recognition.
    var words: [String] = []

    func screenPoint(x: Double, y: Double) -> CGPoint {
        let fx = min(max(x / Double(width), 0), 1)
        let fy = min(max(y / Double(height), 0), 1)
        return CGPoint(x: screenFrame.minX + fx * screenFrame.width,
                       y: screenFrame.maxY - fy * screenFrame.height)
    }
}

actor ScreenGrabber {
    static let shared = ScreenGrabber()

    /// Longest side sent to the model. Smaller means a faster upload and a
    /// faster prefill; 1280 still keeps UI text readable.
    private let maxSide: CGFloat = 1280
    private var content: SCShareableContent?
    private var fetchedAt = Date.distantPast

    /// The first ScreenCaptureKit capture in a process costs ~400 ms; later
    /// ones ~55 ms. Pay that once at launch with a throwaway shot. Skipped
    /// without permission so launching never triggers a prompt.
    func prewarm() async {
        guard CGPreflightScreenCaptureAccess() else { return }
        _ = try? await shareable(force: true)
        _ = try? await capture()
    }

    private func shareable(force: Bool = false) async throws -> SCShareableContent {
        if !force, let content, Date().timeIntervalSince(fetchedAt) < 60 { return content }
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        content = c
        fetchedAt = Date()
        return c
    }

    func capture() async throws -> Shot {
        let (screenFrame, displayID) = await MainActor.run { () -> (CGRect, CGDirectDisplayID) in
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            return (screen.frame, id)
        }

        var c = try await shareable()
        if !c.displays.contains(where: { $0.displayID == displayID }) { c = try await shareable(force: true) }
        guard let display = c.displays.first(where: { $0.displayID == displayID }) ?? c.displays.first else {
            throw LLMError.api("No display to capture")
        }

        // Leave Peek's own panel and pointer out of the picture.
        let mine = c.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])

        let w = CGFloat(display.width), h = CGFloat(display.height)
        let scale = min(1, maxSide / max(w, h))
        let config = SCStreamConfiguration()
        config.width = Int((w * scale).rounded())
        config.height = Int((h * scale).rounded())
        config.showsCursor = true
        config.capturesAudio = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let jpeg = Self.jpeg(image, quality: 0.6) else { throw LLMError.api("Could not encode screenshot") }
        return Shot(jpeg: jpeg, width: image.width, height: image.height, screenFrame: screenFrame)
    }

    /// A 160-px grey thumbnail of the screen, for telling when it stops changing.
    func thumbnail() async -> [UInt8]? {
        guard let c = try? await shareable(),
              let display = c.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? c.displays.first else { return nil }
        let mine = c.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 160
        config.height = max(1, Int(160 * CGFloat(display.height) / CGFloat(display.width)))
        config.showsCursor = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    /// Waits until the screen has stopped changing (a page finished loading,
    /// an app finished opening), up to `limit` seconds. Returns how long it took.
    /// With a `baseline` (the screen before the actions), it first waits for
    /// the screen to change, so a blank, still-loading page isn't mistaken
    /// for a finished one.
    @discardableResult
    func settle(limit: Double, baseline: [UInt8]? = nil) async -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        var last = await thumbnail()
        var changedFromBaseline = baseline == nil || Self.difference(baseline, last) > 0.01
        var calm = 0
        while CFAbsoluteTimeGetCurrent() - start < limit {
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard let now = await thumbnail() else { break }
            if !changedFromBaseline {
                changedFromBaseline = Self.difference(baseline, now) > 0.01
                // Nothing happened at all after 1.2 s: stop waiting for a change.
                if !changedFromBaseline, CFAbsoluteTimeGetCurrent() - start < 1.2 { last = now; continue }
                changedFromBaseline = true
            }
            calm = Self.difference(last, now) < 0.004 ? calm + 1 : 0
            if calm >= 3 { break }
            last = now
        }
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// Share of thumbnail pixels that changed noticeably.
    private static func difference(_ a: [UInt8]?, _ b: [UInt8]?) -> Double {
        guard let a, let b, a.count == b.count, !a.isEmpty else { return 1 }
        var changed = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 12 { changed += 1 }
        return Double(changed) / Double(a.count)
    }

    private static func jpeg(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
