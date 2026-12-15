import AppKit
import SwiftUI

@MainActor
final class PointerModel: ObservableObject {
    @Published var position: CGPoint = .zero
    @Published var label = ""
    @Published var visible = false
    @Published var arrived = false
}

/// A click-through layer over the whole screen where Peek's own cursor
/// flies to the thing the model is talking about.
@MainActor
final class PointerOverlay {
    private let model = PointerModel()
    private var window: NSPanel?
    private var hideWork: DispatchWorkItem?

    func point(to target: CGPoint, label: String) {
        let screen = NSScreen.screens.first { NSMouseInRect(target, $0.frame, false) } ?? NSScreen.main!
        let w = window ?? makeWindow()
        window = w
        if w.frame != screen.frame { w.setFrame(screen.frame, display: false) }

        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - screen.frame.minX, y: screen.frame.maxY - p.y) }

        var mouse = NSEvent.mouseLocation
        if !NSMouseInRect(mouse, screen.frame, false) { mouse = CGPoint(x: screen.frame.midX, y: screen.frame.midY) }

        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            model.position = local(mouse)
            model.label = label
            model.arrived = false
            model.visible = true
        }
        w.orderFrontRegardless()

        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        DispatchQueue.main.async { [model] in
            if reduce {
                model.position = local(target)
                model.arrived = true
                return
            }
            withAnimation(.spring(duration: 0.55, bounce: 0.12)) {
                model.position = local(target)
            } completion: {
                model.arrived = true
            }
        }

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 7, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        guard model.visible else { return }
        withAnimation(.easeOut(duration: 0.18)) { model.visible = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            if self?.model.visible == false { self?.window?.orderOut(nil) }
        }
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
        ZStack(alignment: .topLeading) {
            if model.visible {
                ZStack(alignment: .topLeading) {
                    ArrivalRing(active: model.arrived)
                        .offset(x: -18, y: -18)
                    CursorShape()
                        .fill(LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 1), Color(red: 0.42, green: 0.33, blue: 0.98)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(CursorShape().stroke(.white, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)))
                        .frame(width: 22, height: 26)
                        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                    if !model.label.isEmpty {
                        Text(model.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color(red: 0.4, green: 0.4, blue: 0.98)))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                            .fixedSize()
                            .offset(x: 20, y: 24)
                    }
                }
                .offset(x: model.position.x, y: model.position.y)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Tip at (0,0): the classic arrow, slightly softened.
struct CursorShape: Shape {
    func path(in r: CGRect) -> Path {
        let sx = r.width / 22, sy = r.height / 26
        var p = Path()
        p.move(to: CGPoint(x: 1 * sx, y: 1 * sy))
        p.addLine(to: CGPoint(x: 1 * sx, y: 21 * sy))
        p.addLine(to: CGPoint(x: 6.5 * sx, y: 16 * sy))
        p.addLine(to: CGPoint(x: 10 * sx, y: 24 * sy))
        p.addLine(to: CGPoint(x: 13.5 * sx, y: 22.5 * sy))
        p.addLine(to: CGPoint(x: 10 * sx, y: 15 * sy))
        p.addLine(to: CGPoint(x: 17 * sx, y: 15 * sy))
        p.closeSubpath()
        return p
    }
}

/// One soft pulse when the pointer lands, so the eye finds it.
struct ArrivalRing: View {
    let active: Bool
    @StateObject private var state = Flag()
    private var go: Bool { state.on }

    var body: some View {
        Circle()
            .stroke(Color(red: 0.4, green: 0.45, blue: 1), lineWidth: 2)
            .frame(width: 36, height: 36)
            .scaleEffect(go ? 1.5 : 0.6)
            .opacity(go ? 0 : (active ? 0.9 : 0))
            .onChange(of: active) { _, now in
                guard now else { state.on = false; return }
                withAnimation(.easeOut(duration: 0.6)) { state.on = true }
            }
    }
}
