import AppKit
import SwiftUI

@MainActor
final class PointerModel: ObservableObject {
    @Published var position: CGPoint = .zero
    @Published var text = ""
    @Published var visible = false
    @Published var bubbleOnLeft = false
}

/// Peek's own cursor: a dot that moves to whatever Peek is pointing at or
/// working on, with a bubble saying what it sees and does. Click-through,
/// and left out of screenshots.
@MainActor
final class PointerOverlay {
    private let model = PointerModel()
    private var window: NSPanel?
    private var screenFrame: CGRect = .zero
    private var hideWork: DispatchWorkItem?
    static let accent = Color(red: 0.33, green: 0.42, blue: 0.98)

    /// Moves the dot to `target` (AppKit coordinates) and shows `text` beside it.
    /// With no target, the dot stays where it is (or starts just under the bar).
    func show(at target: CGPoint?, text: String, start: CGPoint? = nil) {
        hideWork?.cancel()
        let anchor = target ?? (model.visible ? globalPosition : (start ?? NSEvent.mouseLocation))
        let screen = NSScreen.screens.first { NSMouseInRect(anchor, $0.frame, false) } ?? NSScreen.main!
        let w = window ?? makeWindow()
        window = w
        if screenFrame != screen.frame {
            screenFrame = screen.frame
            w.setFrame(screen.frame, display: false)
        }

        let wasVisible = model.visible
        if !wasVisible {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                model.position = local(start ?? anchor)
                model.visible = true
            }
            w.orderFrontRegardless()
        }
        model.text = text
        let dest = local(anchor)
        let move = {
            self.model.position = dest
            self.model.bubbleOnLeft = dest.x > self.screenFrame.width * 0.62
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || dest == model.position {
            move()
        } else {
            DispatchQueue.main.async { withAnimation(.spring(duration: 0.5, bounce: 0.1)) { move() } }
        }
    }

    func setText(_ text: String) {
        guard model.visible else { return }
        model.text = text
    }

    func hide(after delay: Double = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model.visible else { return }
            withAnimation(.easeOut(duration: 0.18)) { self.model.visible = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                if self?.model.visible == false { self?.window?.orderOut(nil) }
            }
        }
        hideWork = work
        if delay == 0 { work.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    }

    private var globalPosition: CGPoint {
        CGPoint(x: screenFrame.minX + model.position.x, y: screenFrame.maxY - model.position.y)
    }

    private func local(_ p: CGPoint) -> CGPoint {
        let f = NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }?.frame ?? screenFrame
        return CGPoint(x: p.x - f.minX, y: f.maxY - p.y)
    }

    private func makeWindow() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: PointerView(model: model))
        return p
    }
}

struct PointerView: View {
    @ObservedObject var model: PointerModel

    var body: some View {
        let left = model.bubbleOnLeft
        return ZStack(alignment: .topLeading) {
            if model.visible {
                // A zero-size anchor at the dot's position; the dot and bubble
                // hang off it by alignment guides.
                Color.clear.frame(width: 0, height: 0).overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if !model.text.isEmpty {
                        Text(model.text)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .lineSpacing(2.5)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .frame(maxWidth: 420, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(PointerOverlay.accent))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
                            // Centre the bubble vertically on the dot, beside it.
                            .alignmentGuide(.top) { $0[VerticalAlignment.center] }
                            .alignmentGuide(.leading) { left ? $0[.trailing] + 16 : -16 }
                            .transition(.opacity)
                    }
                    Circle()
                        .fill(PointerOverlay.accent)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2.5))
                        .frame(width: 20, height: 20)
                        .shadow(color: .black.opacity(0.3), radius: 5, y: 2)
                        .alignmentGuide(.top) { $0[VerticalAlignment.center] }
                        .alignmentGuide(.leading) { $0[HorizontalAlignment.center] }
                }
                }
                .offset(x: model.position.x, y: model.position.y)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
