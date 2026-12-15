import AppKit
import SwiftUI

/// The command bar's window: a borderless panel at the top centre of the
/// screen that takes typing focus without pulling you out of your app.
final class AssistantPanel: NSPanel {
    static let size = NSSize(width: 640, height: 480)
    var onEscape: (() -> Void)?
    private var previousApp: NSRunningApplication?

    init<Content: View>(content: Content) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        animationBehavior = .none    // opened by a key many times a day: no animation
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(origin: .zero, size: Self.size)
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }

    /// Shows the bar at the top centre of the screen the mouse is on.
    func present(focus: Bool) {
        if !isVisible {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
            let vis = screen.visibleFrame
            let top = vis.maxY - 28
            setFrame(NSRect(x: (vis.midX - Self.size.width / 2).rounded(), y: top - Self.size.height,
                            width: Self.size.width, height: Self.size.height), display: false)
        }
        ignoresMouseEvents = false
        if focus {
            if !NSApp.isActive {
                previousApp = NSWorkspace.shared.frontmostApplication
                NSApp.activate(ignoringOtherApps: true)
            }
            makeKeyAndOrderFront(nil)
        } else {
            orderFrontRegardless()
        }
    }

    /// Where on screen the bar sits, so Peek's dot can start just below it.
    var barBottomCenter: CGPoint { CGPoint(x: frame.midX, y: frame.maxY - 100) }

    /// Keeps the bar visible but hands keyboard focus back to the user's app,
    /// so typing actions land there and not in the bar. Clicks pass through.
    func yieldFocus() {
        ignoresMouseEvents = true
        if let app = previousApp, app != NSRunningApplication.current { app.activate() }
        else if NSApp.isActive { NSApp.hide(nil); orderFrontRegardless() }
        previousApp = nil
    }

    func hide(restoreFocus: Bool = true) {
        orderOut(nil)
        ignoresMouseEvents = false
        if restoreFocus, let app = previousApp, app != NSRunningApplication.current { app.activate() }
        previousApp = nil
    }
}
