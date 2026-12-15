import SwiftUI

struct AssistantView: View {
    @ObservedObject var a: Assistant
    @ObservedObject var listener: Listener
    @ObservedObject var settings: Settings
    @FocusState private var focused: Bool
    @StateObject private var replyHeight = Measured()

    var body: some View {
        VStack(spacing: 0) {
            card
            Spacer(minLength: 0)
        }
        .padding(24) // room for the card's shadow inside the transparent panel
        .frame(width: AssistantPanel.size.width, height: AssistantPanel.size.height, alignment: .top)
        .onChange(of: a.focusToken) { _, _ in focused = true }
        .onExitCommand { a.escape() }
    }

    private var showsBody: Bool {
        switch a.phase {
        case .idle, .listening: !a.reply.isEmpty
        default: true
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            inputRow
            if showsBody {
                Rectangle().fill(.primary.opacity(0.07)).frame(height: 1)
                bodyArea
                footer
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
        .shadow(color: .black.opacity(0.18), radius: 22, y: 12)
    }

    // MARK: Input

    private var inputRow: some View {
        HStack(spacing: 11) {
            StatusOrb(phase: a.phase, level: listener.level)
            if a.phase == .listening {
                Text(listener.transcript.isEmpty ? "Listening…" : listener.transcript)
                    .font(.system(size: 16))
                    .foregroundStyle(listener.transcript.isEmpty ? .secondary : .primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Ask about your screen", text: $a.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($focused)
                    .onSubmit { a.submit() }
            }
            ModelChip(settings: settings, onTap: { a.openSettings?() })
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
    }

    // MARK: Reply

    @ViewBuilder
    private var bodyArea: some View {
        if case let .error(msg) = a.phase {
            Label {
                Text(msg).font(.system(size: 13)).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        } else if a.phase == .thinking && a.reply.isEmpty {
            ThinkingLine(seeing: settings.visionEnabled)
                .padding(16)
        } else {
            // Grows with the reply up to 360 pt, then scrolls and follows the stream.
            ScrollViewReader { proxy in
                ScrollView {
                    replyText
                        .padding(16)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyHeight.value = $0 }
                    Color.clear.frame(height: 1).id("end")
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(replyHeight.value, 44), 360))
                .onChange(of: a.reply) { _, _ in
                    if a.phase == .streaming, replyHeight.value > 360 { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
    }

    private var replyText: some View {
        Text(markdown(a.reply))
            .font(.system(size: 14))
            .lineSpacing(3.5)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if let t = a.ttft {
                Group {
                    Text("first token \(t) ms") + Text(a.total.map { " · \($0) ms" } ?? "")
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
            }
            if a.sawScreen, a.ttft != nil {
                Image(systemName: "eye").font(.system(size: 10)).foregroundStyle(.tertiary)
                    .help("This answer used a screenshot")
            }
            Spacer()
            IconButton(symbol: "plus.bubble", help: "New chat") { a.newChat() }
            IconButton(symbol: "doc.on.doc", help: "Copy reply") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(a.reply, forType: .string)
            }
            Text("esc").font(.system(size: 10, weight: .medium)).foregroundStyle(.tertiary)
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 4).strokeBorder(.tertiary, lineWidth: 0.5))
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
    }
}

// MARK: - Pieces

struct StatusOrb: View {
    let phase: Assistant.Phase
    let level: Float

    private var color: Color {
        switch phase {
        case .listening: Color(red: 1, green: 0.27, blue: 0.3)
        case .thinking, .streaming: Color(red: 0.4, green: 0.45, blue: 1)
        case .error: .orange
        default: .secondary.opacity(0.5)
        }
    }

    var body: some View {
        ZStack {
            if phase == .listening {
                Circle().fill(color.opacity(0.22))
                    .frame(width: 22, height: 22)
                    .scaleEffect(0.7 + CGFloat(level) * 0.6)
                    .animation(.spring(duration: 0.15, bounce: 0), value: level)
            }
            if phase == .thinking {
                // Breathing dot while waiting on the first token.
                TimelineView(.animation) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    Circle().fill(color)
                        .frame(width: 9, height: 9)
                        .opacity(0.65 + 0.35 * cos(t * 2 * .pi / 1.1))
                }
            } else {
                Circle().fill(color).frame(width: 9, height: 9)
            }
        }
        .frame(width: 22, height: 22)
    }
}

struct ThinkingLine: View {
    let seeing: Bool
    var body: some View {
        Text(seeing ? "Looking at your screen…" : "Thinking…")
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ModelChip: View {
    @ObservedObject var settings: Settings
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                if settings.visionEnabled {
                    Image(systemName: "eye").font(.system(size: 9, weight: .semibold))
                }
                Text(settings.provider.shortName).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(.primary.opacity(0.06)))
        }
        .buttonStyle(PressableStyle())
        .help("\(settings.provider.name) · \(settings.model)")
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @StateObject private var hoverState = Flag()
    private var hover: Bool { hoverState.on }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hover ? .primary : .secondary)
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(hover ? 0.07 : 0)))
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
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Tiny observable flag. Stands in for @State, whose macro plugin is not
/// shipped with the Command Line Tools, so the app builds without Xcode.
final class Flag: ObservableObject {
    @Published var on = false
}

final class Measured: ObservableObject {
    @Published var value: CGFloat = 0
}
