import AppKit
import SwiftUI

@MainActor
final class Assistant: ObservableObject {
    enum Phase: Equatable { case idle, listening, thinking, streaming, done, error(String) }

    @Published var phase: Phase = .idle
    @Published var query = ""
    @Published var reply = ""
    @Published var ttft: Int?
    @Published var total: Int?
    @Published var focusToken = 0
    @Published var sawScreen = false

    let settings = Settings.shared
    let listener = Listener()
    private let speaker = Speaker()
    let overlay = PointerOverlay()
    var panel: AssistantPanel!
    var openSettings: (() -> Void)?

    private var history: [ChatMessage] = []
    private var shotTask: Task<Shot?, Never>?
    private var streamTask: Task<Void, Never>?
    private var holdWork: DispatchWorkItem?
    private var keyDown = false

    /// How long the key must be held before it counts as push-to-talk.
    private let holdThreshold = 0.22

    // MARK: Hotkey

    func hotkeyDown() {
        keyDown = true
        // Everything slow starts now, in parallel, while the user is still
        // deciding whether this is a tap or a hold.
        settings.warm()
        startCapture()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.keyDown else { return }
            self.beginListening()
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + holdThreshold, execute: work)
    }

    func hotkeyUp() {
        keyDown = false
        holdWork?.cancel()
        if phase == .listening {
            Task { await finishListening() }
            return
        }
        if panel.isVisible && panel.isKeyWindow { dismiss() } else { showForTyping() }
    }

    // MARK: Flows

    func showForTyping() {
        guard ensureReady() else { return }
        if shotTask == nil { startCapture() }
        if phase == .listening { phase = .idle }
        panel.present(focus: true)
        focusToken &+= 1
    }

    private func beginListening() {
        guard ensureReady() else { return }
        cancelReply()
        reply = ""
        query = ""
        phase = .listening
        panel.present(focus: false)
        do {
            try listener.start()
        } catch {
            Task {
                if await Listener.requestPermissions() {
                    if self.keyDown { try? self.listener.start() } else { self.phase = .idle }
                } else {
                    self.phase = .error("Peek needs Microphone and Speech Recognition access. Turn them on in System Settings › Privacy & Security.")
                }
            }
        }
    }

    private func finishListening() async {
        let text = await listener.stop()
        guard !text.isEmpty else {
            phase = .error("Didn't catch that. Hold the key and speak, or tap it to type.")
            return
        }
        query = text
        submit()
    }

    func submit() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let cfg = settings.snapshot() else { return }
        cancelReply()
        reply = ""
        ttft = nil
        total = nil
        phase = .thinking

        let pending = cfg.vision ? (shotTask ?? captureTask()) : nil
        shotTask = nil
        let speak = settings.speak
        let start = CFAbsoluteTimeGetCurrent()

        streamTask = Task { [weak self] in
            guard let self else { return }
            let shot = await pending?.value
            self.sawScreen = shot != nil
            var msgs = self.history
            msgs.append(ChatMessage(role: "user", text: text, imageJPEG: shot?.jpeg))
            var raw = ""
            var pointed = false
            do {
                for try await chunk in LLMClient.stream(cfg, system: ReplyParser.systemPrompt(shot: shot), messages: msgs, shot: shot) {
                    if Task.isCancelled { return }
                    if self.ttft == nil {
                        self.ttft = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                        self.phase = .streaming
                    }
                    raw += chunk
                    let parsed = ReplyParser.parse(raw)
                    self.reply = parsed.display
                    if !pointed, let p = parsed.point, let shot {
                        pointed = true
                        self.overlay.point(to: shot.screenPoint(x: p.x, y: p.y), label: p.label)
                    }
                    if speak { self.speaker.feed(parsed.display) }
                }
                if Task.isCancelled { return }
                if self.reply.isEmpty, pointed, let p = ReplyParser.parse(raw).point {
                    self.reply = p.label.isEmpty ? "Right here." : "Here: \(p.label)."
                }
                if speak { self.speaker.finish(self.reply) }
                self.total = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                self.phase = self.reply.isEmpty ? .error("The model returned an empty reply.") : .done
                self.history += [ChatMessage(role: "user", text: text), ChatMessage(role: "assistant", text: self.reply)]
                if self.history.count > 8 { self.history.removeFirst(self.history.count - 8) }
                self.query = ""
            } catch is CancellationError {
            } catch let e as URLError where e.code == .cancelled {
            } catch {
                self.phase = .error(error.localizedDescription)
            }
        }
    }

    func dismiss() {
        if phase == .listening {
            Task { _ = await listener.stop() }
            phase = .idle
        }
        panel.hide()
    }

    /// Escape: first stop talking/streaming, then close.
    func escape() {
        if phase == .thinking || phase == .streaming {
            cancelReply()
            phase = .done
            return
        }
        cancelReply()
        dismiss()
    }

    func newChat() {
        cancelReply()
        history.removeAll()
        reply = ""
        query = ""
        phase = .idle
        focusToken &+= 1
    }

    private func cancelReply() {
        streamTask?.cancel()
        streamTask = nil
        speaker.reset()
        overlay.hide()
    }

    private func startCapture() {
        guard settings.visionEnabled else { shotTask = nil; return }
        shotTask = captureTask()
    }

    private func captureTask() -> Task<Shot?, Never> {
        Task.detached(priority: .userInitiated) { try? await ScreenGrabber.shared.capture() }
    }

    private func ensureReady() -> Bool {
        if settings.isReady { return true }
        openSettings?()
        return false
    }
}
