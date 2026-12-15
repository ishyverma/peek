import AppKit
import SwiftUI

/// A Spotlight-style panel: takes keyboard focus without activating the
/// app or pulling the user out of what they were doing.
final class AssistantPanel: NSPanel {
    static let size = NSSize(width: 480, height: 560)
    var onEscape: (() -> Void)?
    /// The app the user was in, so focus goes straight back on close.
    private var previousApp: NSRunningApplication?

    init<Content: View>(content: Content) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false            // the SwiftUI card draws its own
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        animationBehavior = .none    // opened by a hotkey many times a day: no animation
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(origin: .zero, size: Self.size)
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }

    /// Opens just below and right of the cursor, kept inside the screen.
    func present(focus: Bool) {
        if !isVisible {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
            let vis = screen.visibleFrame
            let inset: CGFloat = 24 // matches the card's shadow padding
            var x = mouse.x + 12 - inset
            var top = mouse.y - 14 + inset
            x = min(max(x, vis.minX - inset), vis.maxX - Self.size.width + inset)
            // Keep room for a full reply below the input; near the bottom of
            // the screen the panel shifts up instead of running off it.
            top = min(max(top, vis.minY + 470), vis.maxY + inset)
            setFrame(NSRect(x: x, y: top - Self.size.height, width: Self.size.width, height: Self.size.height), display: false)
        }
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

    func hide(restoreFocus: Bool = true) {
        orderOut(nil)
        if restoreFocus, let app = previousApp, app != NSRunningApplication.current {
            app.activate()
        }
        previousApp = nil
    }
}
