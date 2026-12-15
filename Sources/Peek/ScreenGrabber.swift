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

    private static func jpeg(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
