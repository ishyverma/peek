import SwiftUI

/// The command bar: one input you can type or talk into, with a mic and a
/// stop button. Answers appear in a card below it; task steps appear next
/// to Peek's dot on screen.
struct AssistantView: View {
    @ObservedObject var a: Assistant
    @ObservedObject var listener: Listener
    @ObservedObject var settings: Settings
    @FocusState private var focused: Bool

    /// Strong ease-out: enters start fast and land softly.
    static let easeOut = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.2)

    var body: some View {
        VStack(spacing: 8) {
            bar
            below
                .animation(Self.easeOut, value: belowKey)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 40)
        .padding(.top, 18)
        .frame(width: AssistantPanel.size.width, height: AssistantPanel.size.height, alignment: .top)
        .onChange(of: a.focusToken) { _, _ in focused = true }
        .onExitCommand { a.escape() }
    }

    // MARK: Bar

    private var bar: some View {
        HStack(alignment: .center, spacing: 10) {
            TextField(a.phase == .listening ? "Listening…" : "Ask or tell Peek to do something",
                      text: $a.query, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .lineLimit(1...5)
                .focused($focused)
                .onSubmit { a.submit() }
                .disabled(isConfirming || a.isBusy)
                .padding(.vertical, 15)
            ActionButton(mode: buttonMode, level: listener.level) {
                if a.isBusy { a.escape() } else { a.toggleMic() }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 9)
        .frame(minHeight: 52)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5)
        .shadow(color: .black.opacity(0.14), radius: 18, y: 10)
    }

    private var buttonMode: ActionButton.Mode {
        if a.isBusy { return .stop }
        if a.phase == .listening { return .listening }
        return .mic
    }

    private var isConfirming: Bool {
        if case .confirm = a.phase { return true }
        return false
    }

    /// Changes whenever the content below the bar changes, to drive its transition.
    private var belowKey: String {
        switch a.phase {
        case .thinking, .streaming, .acting: "steps"
        case .confirm: "confirm"
        case .error: "error"
        case .done where !a.reply.isEmpty && !a.replyIsOnPointer: "answer"
        default: "none"
        }
    }

    // MARK: Below the bar

    @ViewBuilder
    private var below: some View {
        switch a.phase {
        case let .confirm(plan):
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Text(plan).font(.system(size: 14)).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Allow") { a.answerConfirm(true) }.keyboardShortcut(.defaultAction)
                        Button("Always allow") { a.answerConfirm(true, always: true) }
                        Spacer()
                        Button("Not now") { a.answerConfirm(false) }.keyboardShortcut(.cancelAction)
                    }
                }
            }
            .transition(.cardEnter)
        case .thinking, .streaming, .acting:
            Card { StepList(lines: a.lines) }
                .transition(.cardEnter)
        case let .error(msg):
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(msg).font(.system(size: 13.5)).foregroundStyle(.secondary).lineSpacing(2.5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if a.needsScreenPermission {
                        Button("Open Screen Recording settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }
                    }
                }
            }
            .transition(.cardEnter)
        case .done where !a.reply.isEmpty && !a.replyIsOnPointer:
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(markdown(a.reply))
                        .font(.system(size: 14))
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(14)
                    if a.lines.count > 2 {
                        Divider().opacity(0.5)
                        StepList(lines: a.lines)
                    }
                    HStack(spacing: 2) {
                        if let t = a.total {
                            Text(String(format: "%.1f s", Double(t) / 1000))
                                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        IconButton(symbol: "doc.on.doc", help: "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(a.reply, forType: .string)
                        }
                        IconButton(symbol: "xmark", help: "Clear") { a.newChat() }
                    }
                }
            }
            .transition(.cardEnter)
        default:
            EmptyView()
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

private struct BlurEffect: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View { content.blur(radius: radius) }
}

extension AnyTransition {
    /// A 3-pt blur that hides the overlap when one text or icon replaces another.
    static var softBlur: AnyTransition {
        .modifier(active: BlurEffect(radius: 3), identity: BlurEffect(radius: 0))
    }

    /// Cards come in slightly smaller and faded from just under the bar, and
    /// leave faster than they arrive.
    static var cardEnter: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.98, anchor: .top)).combined(with: .offset(y: -4)),
            removal: .opacity.animation(.easeOut(duration: 0.12))
        )
    }
}

// MARK: - Pieces

struct Card<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: 560, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.15), radius: 16, y: 8)
    }
}

/// The live list of what Peek is doing: a spinner on the current step, a
/// tick on finished ones, and how long each took. New lines fade in.
struct StepList: View {
    let lines: [Assistant.StepLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(lines.suffix(12)) { l in
                HStack(spacing: 9) {
                    Group {
                        switch l.state {
                        case .running: ProgressView().controlSize(.mini).scaleEffect(0.8)
                        case .done: Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                        case .failed: Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.orange)
                        }
                    }
                    .frame(width: 14, height: 14)
                    Text(l.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(l.state == .running ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let ms = l.ms, ms >= 50 {
                        Text(ms >= 1000 ? String(format: "%.1f s", Double(ms) / 1000) : "\(ms) ms")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .transition(.opacity.combined(with: .offset(y: -3)).combined(with: .softBlur))
            }
        }
        .animation(.easeOut(duration: 0.16), value: lines)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Opening youtube.com in Brave · Esc to stop", crossfading with a light
/// blur as each step replaces the last.
struct StatusLine: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Dots()
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .id(text)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .softBlur),
                    removal: .opacity.animation(.easeOut(duration: 0.1))))
        }
        .animation(.easeOut(duration: 0.16), value: text)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5)
        .shadow(color: .black.opacity(0.10), radius: 8, y: 4)
    }
}

/// The bar's single button: mic, then a live level while listening, then
/// stop while Peek works. Icons swap with a short blur so it reads as one
/// control changing, not two.
struct ActionButton: View {
    enum Mode { case mic, listening, stop }
    let mode: Mode
    let level: Float
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(fill)
                    .scaleEffect(mode == .listening ? 1 + CGFloat(level) * 0.25 : 1)
                    .animation(.spring(duration: 0.15, bounce: 0), value: level)
                Image(systemName: symbol)
                    .font(.system(size: mode == .stop ? 11 : 15, weight: .semibold))
                    .foregroundStyle(mode == .mic ? Color.primary.opacity(0.7) : .white)
                    .id(symbol)
                    .transition(.opacity.combined(with: .softBlur).combined(with: .scale(scale: 0.8)))
            }
            .frame(width: 34, height: 34)
            .animation(.easeOut(duration: 0.15), value: mode)
        }
        .buttonStyle(PressableStyle())
        .help(mode == .stop ? "Stop (Esc)" : mode == .listening ? "Send" : "Talk (or hold fn)")
    }

    private var symbol: String {
        switch mode {
        case .mic: "mic"
        case .listening: "arrow.up"
        case .stop: "stop.fill"
        }
    }

    private var fill: Color {
        switch mode {
        case .mic: .primary.opacity(0.0)
        case .listening: Color(red: 0.95, green: 0.27, blue: 0.3)
        case .stop: .primary
        }
    }
}

struct Dots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(Color.secondary)
                        .frame(width: 4.5, height: 4.5)
                        .opacity(0.3 + 0.7 * max(0, sin(t * 6 - Double(i) * 0.9)))
                }
            }
        }
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @StateObject private var hoverState = Flag()

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hoverState.on ? .primary : .secondary)
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(hoverState.on ? 0.07 : 0)))
        }
        .buttonStyle(PressableStyle())
        .onHover { hoverState.on = $0 }
        .help(help)
    }
}

/// Press feedback: a quick, subtle scale-down so clicks feel heard.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Tiny observable flag. Stands in for @State, whose macro plugin is not
/// shipped with the Command Line Tools, so the app builds without Xcode.
final class Flag: ObservableObject {
    @Published var on = false
}
