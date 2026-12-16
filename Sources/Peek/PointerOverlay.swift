import AppKit
import SwiftUI

@MainActor
final class PointerModel: ObservableObject {
    enum Mood: Equatable {
        /// Sitting beside your cursor, listening quietly.
        case resting
        /// Hearing speech that may not be for Peek: caption shown faintly.
        case hearing
        /// Taking a command (fn held, or "Peek" was said).
        case listening
        /// Looking at the screen and deciding what to do.
        case thinking
        /// Moving and clicking.
        case working
        /// Showing an answer.
        case answering
    }

    @Published var position: CGPoint = .zero
    @Published var text = ""
    @Published var visible = false
    @Published var mood: Mood = .resting
    @Published var level: Float = 0
    @Published var showStop = false
    @Published var pillBelow = true
    /// Which way the pill hangs off the blob near the screen's edges: -1 right of it, 0 centred, 1 left of it.
    @Published var pillEdge = 0
    /// The stop button's frame in the window (top-left origin), for hit testing.
    var stopFrame: CGRect = .zero
}

/// Peek on screen: a small living blob beside your cursor. It listens, shows
/// what it heard in a pill under it, and when it works it leaves your cursor
/// and flies to each thing it clicks. The pill carries a stop button.
///
/// The window lets every click through except on the stop button, and it is
/// left out of Peek's own screenshots.
@MainActor
final class PointerOverlay {
    private let model = PointerModel()
    private var window: NSPanel?
    private var screenFrame: CGRect = .zero
    private var hideWork: DispatchWorkItem?
    private var timer: Timer?
    /// Stay beside the user's cursor (off while Peek works somewhere).
    private var following = true
    static let accent = Color(red: 0.33, green: 0.42, blue: 0.98)

    /// Keep the blob on screen when idle (always listening and turned on in Settings).
    var stayVisible = false { didSet { if stayVisible, !model.visible { rest() } else if !stayVisible, model.mood == .resting { hide() } } }
    var onStop: (() -> Void)?

    var level: Float {
        get { model.level }
        set { if abs(newValue - model.level) > 0.02 { model.level = newValue } }
    }

    // MARK: States

    /// Back beside the cursor, quiet. Hidden instead if it shouldn't stay up.
    func rest() {
        hideWork?.cancel()
        guard stayVisible else { hide(); return }
        following = true
        set(mood: .resting, text: "", stop: false)
        appear(at: followPoint)
    }

    /// Speech that may or may not be a command: shown faintly by the cursor.
    func hear(_ text: String) {
        guard model.mood == .resting || model.mood == .hearing || !model.visible else { return }
        hideWork?.cancel()
        following = true
        set(mood: .hearing, text: text, stop: false)
        appear(at: followPoint)
    }

    /// Taking a command.
    func listen(_ text: String) {
        hideWork?.cancel()
        following = true
        set(mood: .listening, text: text, stop: false)
        appear(at: followPoint)
    }

    /// Working out what to do: the blob stops where it is.
    func think(_ text: String) {
        hideWork?.cancel()
        following = false
        set(mood: .thinking, text: text, stop: true)
        appear(at: model.visible ? globalPosition : followPoint)
    }

    /// Flies to `target` (AppKit coordinates) with a caption, and returns once it has arrived.
    func work(at target: CGPoint?, text: String) async {
        hideWork?.cancel()
        following = false
        set(mood: .working, text: text, stop: true)
        guard let target else { appear(at: model.visible ? globalPosition : followPoint); return }
        let far = hypot(target.x - globalPosition.x, target.y - globalPosition.y) > 4
        appear(at: target)
        if far, model.visible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    func caption(_ text: String) {
        let text = String(text.drop { " .,;:-".contains($0) })
        guard model.visible, model.text != text else { return }
        model.text = text
    }

    /// An answer, at the thing it's about or beside the cursor.
    func show(at target: CGPoint?, text: String, start: CGPoint? = nil) {
        hideWork?.cancel()
        following = target == nil && model.mood != .thinking && model.mood != .working
        set(mood: .answering, text: text, stop: false)
        appear(at: target ?? (model.visible ? globalPosition : followPoint))
    }

    func setText(_ text: String) { caption(text) }

    /// Ends what's on screen: back to resting if Peek stays up, otherwise gone.
    func hide(after delay: Double = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.stayVisible {
                if self.model.mood != .resting { self.rest() }
                return
            }
            guard self.model.visible else { return }
            withAnimation(.easeOut(duration: 0.18)) { self.model.visible = false }
            self.stopTimer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                if self?.model.visible == false { self?.window?.orderOut(nil) }
            }
        }
        hideWork = work
        if delay == 0 { work.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    }

    // MARK: Moving

    private func set(mood: PointerModel.Mood, text: String, stop: Bool) {
        if model.mood != mood { withAnimation(.spring(duration: 0.3, bounce: 0.2)) { model.mood = mood } }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters.subtracting(["?", "!", "\"", "'"])))
            .isEmpty ? "" : String(text.drop { " .,;:-".contains($0) })
        if model.text != text { model.text = text }
        if model.showStop != stop { model.showStop = stop }
    }

    /// Below and to the right of the cursor, like a buddy walking beside it.
    private var followPoint: CGPoint {
        let m = NSEvent.mouseLocation
        return CGPoint(x: m.x + 26, y: m.y - 30)
    }

    private func appear(at anchor: CGPoint) {
        let screen = NSScreen.screens.first { NSMouseInRect(anchor, $0.frame, false) } ?? NSScreen.main!
        let w = window ?? makeWindow()
        window = w
        if screenFrame != screen.frame {
            screenFrame = screen.frame
            w.setFrame(screen.frame, display: false)
            if model.visible { // moved to another display: jump, don't glide across
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { model.position = local(anchor) }
            }
        }
        let dest = local(anchor)
        if !model.visible {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { place(dest) }
            withAnimation(.spring(duration: 0.35, bounce: 0.3)) { model.visible = true }
            w.orderFrontRegardless()
        } else if dest != model.position {
            let animate = !following && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let move = { self.place(dest) }
            if animate { withAnimation(.spring(duration: 0.32, bounce: 0.12)) { move() } } else { move() }
        }
        startTimer()
    }

    /// 60 times a second: follow the cursor, and let clicks reach the stop button only.
    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    private var lastMouse: CGPoint = .zero

    private func tick() {
        guard model.visible, let w = window else { return }
        let mouse = NSEvent.mouseLocation
        if following, mouse != lastMouse {
            lastMouse = mouse
            let target = followPoint
            if !NSMouseInRect(target, screenFrame, false) { appear(at: target); return }
            // Trail the cursor a little, so it feels attached rather than glued.
            let dest = local(target)
            let p = model.position
            let next = CGPoint(x: p.x + (dest.x - p.x) * 0.45, y: p.y + (dest.y - p.y) * 0.45)
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { place(hypot(dest.x - next.x, dest.y - next.y) < 0.5 ? dest : next) }
        } else if following, model.position != local(followPoint) {
            let dest = local(followPoint), p = model.position
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                let next = CGPoint(x: p.x + (dest.x - p.x) * 0.45, y: p.y + (dest.y - p.y) * 0.45)
                model.position = hypot(dest.x - next.x, dest.y - next.y) < 0.5 ? dest : next
            }
        }
        let overStop = model.showStop && model.stopFrame.insetBy(dx: -4, dy: -4).contains(local(mouse))
        if w.ignoresMouseEvents == overStop { w.ignoresMouseEvents = !overStop }
    }

    private func place(_ dest: CGPoint) {
        model.position = dest
        let below = dest.y < screenFrame.height - 140
        let edge = dest.x < 200 ? -1 : (dest.x > screenFrame.width - 200 ? 1 : 0)
        if model.pillBelow != below { model.pillBelow = below }
        if model.pillEdge != edge { model.pillEdge = edge }
    }

    private var globalPosition: CGPoint {
        CGPoint(x: screenFrame.minX + model.position.x, y: screenFrame.maxY - model.position.y)
    }

    private func local(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - screenFrame.minX, y: screenFrame.maxY - p.y)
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
        p.contentView = FirstClickHost(rootView: PointerView(model: model, onStop: { [weak self] in self?.onStop?() }))
        return p
    }
}

/// Takes the first click even though Peek's app isn't active.
private final class FirstClickHost<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct StopFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue(); if n != .zero { value = n }
    }
}

struct PointerView: View {
    @ObservedObject var model: PointerModel
    var onStop: () -> Void

    private var orbSize: CGFloat {
        switch model.mood {
        case .resting: 26
        case .hearing: 28
        case .listening: 38 + CGFloat(model.level) * 12
        case .thinking, .working: 34
        case .answering: 30
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.visible {
                Color.clear.frame(width: 0, height: 0).overlay(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        Orb(mood: model.mood, level: model.level)
                            .frame(width: orbSize, height: orbSize)
                            .animation(.spring(duration: 0.18, bounce: 0.3), value: orbSize)
                            .alignmentGuide(.top) { $0[VerticalAlignment.center] }
                            .alignmentGuide(.leading) { $0[HorizontalAlignment.center] }
                        if !model.text.isEmpty || model.showStop {
                            pill
                                .alignmentGuide(.top) { model.pillBelow ? -(orbSize / 2 + 8) : $0.height + orbSize / 2 + 8 }
                                                .alignmentGuide(.leading) { d in
                                    switch model.pillEdge {
                                    case -1: 20
                                    case 1: d.width - 20
                                    default: d.width / 2 - 8
                                    }
                                }
                                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: model.pillBelow ? .top : .bottom)))
                        }
                    }
                }
                .offset(x: model.position.x, y: model.position.y)
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(name: "screen")
        .onPreferenceChange(StopFrameKey.self) { model.stopFrame = $0 }
        .animation(.easeOut(duration: 0.16), value: model.text.isEmpty && !model.showStop)
    }

    private var faint: Bool { model.mood == .hearing || model.mood == .resting }

    /// A capsule for one line; a rounded box once an answer wraps.
    private var shape: RoundedRectangle {
        let w = (model.text as NSString).size(withAttributes: [.font: Self.font]).width
        let wraps = model.mood == .answering && w > 380
        return RoundedRectangle(cornerRadius: wraps ? 16 : 22, style: .continuous)
    }

    private static let font = NSFont.systemFont(ofSize: 14, weight: .medium)

    /// The text's natural width, capped so long answers wrap.
    private var textWidth: CGFloat {
        let cap: CGFloat = model.mood == .answering ? 380 : 300
        let w = (model.text as NSString).size(withAttributes: [.font: Self.font]).width
        return min(ceil(w) + 2, cap)
    }

    private var pill: some View {
        HStack(spacing: 10) {
            if !model.text.isEmpty {
                Text(model.text)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.black.opacity(faint ? 0.5 : 0.86))
                    .lineLimit(model.mood == .answering ? 6 : 2)
                    .truncationMode(.head)
                    .fixedSize(horizontal: false, vertical: true)
                    // The overlay proposes no width, so give the text its own.
                    .frame(width: textWidth, alignment: .leading)
            } else if model.mood == .thinking {
                Text("Looking")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.black.opacity(0.5))
            }
            if model.showStop {
                Button(action: onStop) {
                    ZStack {
                        Circle().fill(.black)
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(.white).frame(width: 8, height: 8)
                    }
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
                }
                .buttonStyle(PressScale())
                .help("Stop (Esc)")
                .background(GeometryReader { g in
                    Color.clear.preference(key: StopFrameKey.self, value: g.frame(in: .named("screen")))
                })
            }
        }
        .padding(.leading, model.text.isEmpty && model.mood != .thinking ? 6 : 16)
        .padding(.trailing, model.showStop ? 6 : 16)
        .padding(.vertical, model.showStop ? 6 : 10)
        .background(shape.fill(.white.opacity(faint ? 0.78 : 0.96)))
        .overlay(shape.strokeBorder(.black.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 12, y: 5)
        .shadow(color: .black.opacity(0.08), radius: 1, y: 0.5)
    }
}

private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// A soft blue blob: overlapping gradient lobes that drift and breathe. It
/// sits still at rest, sways with your voice while listening, and swirls
/// while thinking.
struct Orb: View {
    let mood: PointerModel.Mood
    let level: Float

    private var speed: Double {
        switch mood {
        case .resting: 0.25
        case .hearing: 0.5
        case .listening: 0.9
        case .thinking: 2.2
        case .working: 1.4
        case .answering: 0.6
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: mood == .resting)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate * speed
            GeometryReader { g in
                let s = g.size.width
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 0.62, green: 0.86, blue: 1.0), Color(red: 0.26, green: 0.56, blue: 0.97)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: s * 0.78, height: s * 0.78)
                    lobe(Color(red: 0.45, green: 0.80, blue: 1.0), s, t, 0)
                    lobe(Color(red: 0.20, green: 0.50, blue: 0.97), s, t, 2.1)
                    lobe(Color(red: 0.56, green: 0.66, blue: 1.0), s, t, 4.2)
                    Circle()
                        .fill(RadialGradient(colors: [.white.opacity(0.7), .white.opacity(0)],
                                             center: UnitPoint(x: 0.32, y: 0.28), startRadius: 0, endRadius: s * 0.32))
                        .frame(width: s * 0.8, height: s * 0.8)
                    Image(systemName: "cursorarrow")
                        .font(.system(size: s * 0.36, weight: .black))
                        .foregroundStyle(Color(red: 0.16, green: 0.36, blue: 0.86).opacity(mood == .resting ? 0.75 : 0.9))
                        .rotationEffect(.degrees(mood == .thinking ? sin(t * 2) * 8 : 0))
                }
                .frame(width: s, height: s)
                .compositingGroup()
                .shadow(color: Color(red: 0.2, green: 0.45, blue: 1).opacity(0.35), radius: s * 0.22, y: s * 0.06)
            }
        }
        .opacity(mood == .resting ? 0.85 : 1)
    }

    private func lobe(_ color: Color, _ s: CGFloat, _ t: Double, _ phase: Double) -> some View {
        let wobble = mood == .listening ? Double(level) * 0.18 : 0
        let r = s * (0.13 + wobble * 0.5)
        let x = cos(t + phase) * r, y = sin(t * 1.3 + phase) * r
        let scale = 0.78 + 0.08 * sin(t * 1.7 + phase) + wobble
        return Circle()
            .fill(RadialGradient(colors: [color.opacity(0.95), color.opacity(0.55), color.opacity(0)], center: .center, startRadius: 0, endRadius: s * 0.5))
            .frame(width: s * scale, height: s * scale)
            .offset(x: x, y: y)
    }
}
