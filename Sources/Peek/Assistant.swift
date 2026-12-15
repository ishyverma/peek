import AppKit
import Combine
import SwiftUI

@MainActor
final class Assistant: ObservableObject {
    enum Phase: Equatable {
        case idle, listening, thinking, streaming, done
        case acting(String)      // a step of a task, e.g. "Clicking Search"
        case confirm(String)     // waiting for the user to allow a task
        case error(String)
    }

    @Published var phase: Phase = .idle
    @Published var query = ""
    @Published var reply = ""
    @Published var total: Int?
    @Published var focusToken = 0
    @Published var steps = 0
    /// True when the answer is shown in a bubble at the thing it's about.
    @Published var replyIsOnPointer = false
    @Published var needsScreenPermission = false
    /// Earlier commands are only remembered for a short while, so a new
    /// command isn't answered with the context of an old one.
    private var lastFinished = Date.distantPast
    private var lastAction = ""

    let settings = Settings.shared
    let listener = Listener()
    let overlay = PointerOverlay()
    var panel: AssistantPanel!
    var openSettings: (() -> Void)?

    /// Lets the command-line `--do` mode act without changing saved settings.
    var allowForThisRun = false

    private var history: [ChatMessage] = []
    private var shotTask: Task<Shot?, Never>?
    private var runTask: Task<Void, Never>?
    private var holdWork: DispatchWorkItem?
    private var keyHeld = false
    private var confirmation: CheckedContinuation<Bool, Never>?
    private var escMonitors: [Any] = []
    private var bag = Set<AnyCancellable>()

    private let holdThreshold = 0.22
    private let maxSteps = 20

    init() {
        // What you say appears in the bar as you say it.
        listener.$transcript
            .sink { [weak self] t in
                guard let self, self.phase == .listening, !t.isEmpty else { return }
                self.query = t
            }
            .store(in: &bag)
    }

    var isBusy: Bool {
        switch phase {
        case .thinking, .streaming, .acting, .confirm: true
        default: false
        }
    }

    var statusLine: String {
        switch phase {
        case let .acting(step): "\(step) · Esc to stop"
        case .thinking where steps > 0: "Looking at the screen · Esc to stop"
        case .streaming where steps > 0: "Working · Esc to stop"
        default: settings.visionEnabled ? "Looking at your screen" : "Thinking"
        }
    }

    // MARK: ⌥Space: tap to open the bar, hold to talk

    func hotkeyDown() {
        keyHeld = true
        prepare()
        scheduleListening(after: holdThreshold)
    }

    func hotkeyUp() {
        keyHeld = false
        holdWork?.cancel()
        if phase == .listening { Task { await finishListening() }; return }
        if panel.isVisible && panel.isKeyWindow { dismiss() } else { showForTyping() }
    }

    // MARK: fn: hold to talk

    func fnDown() {
        Log.write("fn down")
        keyHeld = true
        if isBusy { stop(message: nil) }
        prepare()
        scheduleListening(after: 0.15)
    }

    func fnUp() {
        keyHeld = false
        holdWork?.cancel()
        if phase == .listening { Task { await finishListening() } }
    }

    /// fn was used for a shortcut (fn+arrow...), not for talking.
    func fnCancel() {
        keyHeld = false
        holdWork?.cancel()
        if phase == .listening {
            Task { _ = await listener.stop() }
            phase = .idle
        }
    }

    func toggleMic() {
        if phase == .listening {
            Task { await finishListening() }
        } else {
            prepare()
            beginListening()
        }
    }

    private func prepare() {
        settings.warm()
        startCapture()
    }

    private func scheduleListening(after delay: Double) {
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.keyHeld else { return }
            self.beginListening()
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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
        Log.write("begin listening, ready=\(settings.isReady)")
        guard ensureReady() else { return }
        if isBusy { stop(message: nil) }
        query = ""
        reply = ""
        phase = .listening
        panel.present(focus: false)
        do {
            try listener.start()
        } catch {
            Log.write("listener start failed: \(error.localizedDescription)")
            Task {
                if await Listener.requestPermissions() {
                    if self.phase == .listening { try? self.listener.start() }
                } else {
                    self.phase = .error("Peek needs Microphone and Speech Recognition access. Turn them on in Settings.")
                }
            }
        }
    }

    private func finishListening() async {
        let text = await listener.stop()
        Log.write("heard: \"\(text)\"")
        if !text.isEmpty { query = text }
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { phase = .idle; return }
        submit()
    }

    func submit() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, settings.snapshot() != nil else { return }
        stop(message: nil)
        reply = ""
        total = nil
        steps = 0
        replyIsOnPointer = false
        phase = .thinking
        let first = settings.visionEnabled ? (shotTask ?? captureTask()) : nil
        shotTask = nil
        runTask = Task { [weak self] in await self?.run(text, firstShot: first) }
    }

    // MARK: The answer / task loop

    private func run(_ question: String, firstShot: Task<Shot?, Never>?) async {
        guard let cfg = settings.snapshot() else { return }
        if Date().timeIntervalSince(lastFinished) > 90 { history.removeAll() }
        needsScreenPermission = false
        Log.write("command: \"\(question)\"")
        let agentOn = settings.agentMode != .off || allowForThisRun
        let system = ReplyParser.systemPrompt(agent: agentOn)
        let start = CFAbsoluteTimeGetCurrent()
        var pendingShot = firstShot
        var turn = question
        var allowed = settings.agentMode == .always || allowForThisRun

        for step in 0..<maxSteps {
            let shot = await pendingShot?.value
            if Task.isCancelled { return }
            if pendingShot != nil, shot == nil {
                Log.write("screenshot failed, screen recording allowed=\(CGPreflightScreenCaptureAccess())")
                CGRequestScreenCaptureAccess()
                phase = .error("Peek can't see your screen. Turn Peek on in System Settings › Privacy & Security › Screen & System Audio Recording, then ask again.")
                needsScreenPermission = true
                return
            }
            var text = turn
            if let shot {
                text = "(Screenshot attached: \(shot.width)x\(shot.height) pixels.)\n\(shot.context)\n" + (step == 0 ? "Command: " : "") + text
            }
            let stepStart = CFAbsoluteTimeGetCurrent()
            var firstToken: Int?
            let msgs = history + [ChatMessage(role: "user", text: text, imageJPEG: shot?.jpeg)]

            var raw = ""
            var pointed = false
            let number = steps + 1
            do {
                for try await chunk in LLMClient.stream(cfg, system: system, messages: msgs, shot: shot) {
                    if Task.isCancelled { return }
                    if phase == .thinking { phase = .streaming }
                    if firstToken == nil { firstToken = Int((CFAbsoluteTimeGetCurrent() - stepStart) * 1000) }
                    raw += chunk
                    let p = ReplyParser.parse(raw)
                    reply = p.display
                    if step > 0 {
                        // Mid-task: nothing on screen but the bar's status line.
                    } else if !pointed, let pt = p.point, let shot {
                        // A "where is..." answer: say it right at the spot.
                        pointed = true
                        replyIsOnPointer = true
                        overlay.show(at: shot.screenPoint(x: pt.x, y: pt.y), text: p.display, start: panel.barBottomCenter)
                    } else if pointed {
                        overlay.setText(p.display)
                    }
                }
            } catch is CancellationError { return
            } catch let e as URLError where e.code == .cancelled { return
            } catch {
                Log.write("model error: \(error.localizedDescription)")
                phase = .error(error.localizedDescription)
                overlay.hide()
                return
            }
            if Task.isCancelled { return }

            let parsed = ReplyParser.parse(raw)
            Log.write("step \(step + 1): first token \(firstToken ?? -1) ms, model \(Int((CFAbsoluteTimeGetCurrent() - stepStart) * 1000)) ms, \(parsed.actions.count) actions: \(raw.replacingOccurrences(of: "\n", with: " ").prefix(300))")
            if reply.isEmpty, let pt = parsed.point { reply = pt.label.isEmpty ? "Right here." : "Here: \(pt.label)." }
            history.append(ChatMessage(role: "user", text: turn))
            history.append(ChatMessage(role: "assistant", text: raw))

            let actions = parsed.actions.filter { $0 != .done }
            if actions.isEmpty || !agentOn { break }

            if !allowed {
                guard await askPermission(reply) else {
                    reply = "Okay, I won't."
                    finishUp(start: start)
                    return
                }
                allowed = true
            }
            guard Executor.isTrusted else {
                Executor.requestTrust()
                phase = .error("Peek needs Accessibility access to use your computer. Allow it in System Settings, then ask again.")
                return
            }

            // Hand the keyboard back to the user's app so typing lands there.
            if step == 0 {
                panel.yieldFocus()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            steps = number
            replyIsOnPointer = false
            overlay.hide()
            let bubble = ""

            watchForEscape(true)
            let before = await ScreenGrabber.shared.thumbnail()
            let urlBefore = ScreenContext.page()?.url
            for action in actions {
                if Task.isCancelled { return }
                phase = .acting(Executor.describe(action))
                lastAction = Executor.describe(action)
                await perform(action, shot: shot, bubble: bubble)
            }
            if parsed.actions.contains(.done) { break }

            if step == maxSteps - 1 {
                reply = "I stopped after \(maxSteps) steps. Tell me to keep going if you want."
                break
            }
            phase = .thinking
            // Wait exactly until the page has loaded and the screen stops
            // changing, not a fixed time.
            let t0 = CFAbsoluteTimeGetCurrent()
            if let link = actions.compactMap({ if case let .url(u) = $0 { return u } else { return nil } }).last {
                let host = URL(string: String(link.split(separator: "|")[0]))?.host?.replacingOccurrences(of: "www.", with: "")
                _ = await ScreenContext.waitForPage(host: host, previousURL: urlBefore, limit: 6)
            } else if actions.contains(where: { if case .click = $0 { return true }; if case .key = $0 { return true }; return false }) {
                // A click may start a navigation: give it a beat, then wait for any load.
                try? await Task.sleep(nanoseconds: 120_000_000)
                if let p = ScreenContext.page(), !p.loaded {
                    _ = await ScreenContext.waitForPage(host: nil, previousURL: nil, limit: 5)
                }
            }
            let waited = CFAbsoluteTimeGetCurrent() - t0 + (await ScreenGrabber.shared.settle(limit: 2, baseline: nil))
            Log.write("settled in \(Int(waited * 1000)) ms")
            pendingShot = captureTask()
            turn = "Done. Here is the screen now. If the task is complete, reply with one short sentence and [DONE]. Otherwise continue with the next actions."
        }
        finishUp(start: start)
    }

    private func firstTarget(_ actions: [ReplyParser.Action], _ shot: Shot?) -> CGPoint? {
        guard let shot else { return nil }
        for a in actions {
            switch a {
            case let .click(x, y, _, _, _), let .scroll(x, y, _), let .drag(x, y, _, _): return shot.screenPoint(x: x, y: y)
            default: continue
            }
        }
        return nil
    }

    private func perform(_ a: ReplyParser.Action, shot: Shot?, bubble: String) async {
        switch a {
        case let .click(x, y, count, right, _):
            guard let shot else { return }
            let p = shot.screenPoint(x: x, y: y)
            await Executor.click(at: p, count: count, right: right)
            try? await Task.sleep(nanoseconds: 120_000_000)
        case let .drag(x1, y1, x2, y2):
            guard let shot else { return }
            await Executor.drag(from: shot.screenPoint(x: x1, y: y1), to: shot.screenPoint(x: x2, y: y2))
        case let .type(t): await Executor.type(t)
        case let .key(k): await Executor.key(k); try? await Task.sleep(nanoseconds: 150_000_000)
        case let .scroll(x, y, amount):
            guard let shot else { return }
            await Executor.scroll(at: shot.screenPoint(x: x, y: y), amount: amount)
        case let .open(app): await Executor.open(app: app)
        case let .url(u): await Executor.open(url: u)
        case let .wait(s): await ScreenGrabber.shared.settle(limit: s)
        case .done: break
        }
    }

    private func finishUp(start: CFAbsoluteTime) {
        watchForEscape(false)
        lastFinished = Date()
        Log.write("finished in \(steps) steps: \(reply)")
        total = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        if reply.isEmpty, steps > 0 { reply = lastAction.isEmpty ? "Done." : "Done. Last step: \(lastAction.prefix(1).lowercased() + lastAction.dropFirst())." }
        phase = reply.isEmpty ? .error("The model returned an empty reply.") : .done
        if history.count > 16 { history.removeFirst(history.count - 16) }
        query = ""
        if replyIsOnPointer {
            overlay.hide(after: 12)
        } else {
            overlay.hide(after: steps > 0 ? 1.2 : 0)
        }
        if !panel.isVisible { panel.present(focus: false) }
    }

    // MARK: Permission

    private func askPermission(_ plan: String) async -> Bool {
        phase = .confirm(plan.isEmpty ? "Peek wants to use your computer for this task." : plan)
        panel.present(focus: true)
        return await withCheckedContinuation { confirmation = $0 }
    }

    func answerConfirm(_ yes: Bool, always: Bool = false) {
        if always { settings.agentMode = .always }
        confirmation?.resume(returning: yes)
        confirmation = nil
    }

    // MARK: Stopping

    func dismiss() {
        if phase == .listening {
            Task { _ = await listener.stop() }
            phase = .idle
        }
        overlay.hide()
        panel.hide()
    }

    /// Escape or the stop button: stop the task first, then close.
    func escape() {
        if phase == .listening {
            Task { _ = await listener.stop() }
            phase = .idle
            return
        }
        if isBusy {
            stop(message: steps > 0 ? "Stopped. You're in control." : nil)
            return
        }
        dismiss()
    }

    func newChat() {
        stop(message: nil)
        history.removeAll()
        reply = ""
        query = ""
        phase = .idle
        focusToken &+= 1
    }

    private func stop(message: String?) {
        runTask?.cancel()
        runTask = nil
        if let c = confirmation { confirmation = nil; c.resume(returning: false) }
        watchForEscape(false)
        overlay.hide()
        if let message {
            reply = message
            replyIsOnPointer = false
            phase = .done
        } else if isBusy {
            phase = .idle
        }
    }

    /// While Peek works, Escape anywhere takes control back. Peek's own
    /// key presses carry a marker and are ignored.
    private func watchForEscape(_ on: Bool) {
        escMonitors.forEach(NSEvent.removeMonitor)
        escMonitors.removeAll()
        guard on else { return }
        let handler: (NSEvent) -> Void = { [weak self] e in
            guard e.keyCode == 53, e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Executor.marker else { return }
            Task { @MainActor in self?.stop(message: "Stopped. You're in control.") }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler) { escMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { handler($0); return $0 }) { escMonitors.append(m) }
    }

    // MARK: Capture

    private func startCapture() {
        guard settings.visionEnabled else { shotTask = nil; return }
        shotTask = captureTask()
    }

    /// Screenshot and Accessibility read run side by side (~60 ms and up to 150 ms).
    private func captureTask() -> Task<Shot?, Never> {
        Task.detached(priority: .userInitiated) {
            let t0 = CFAbsoluteTimeGetCurrent()
            async let snapshot = Task.detached(priority: .userInitiated) { ScreenContext.read() }.value
            guard var shot = try? await ScreenGrabber.shared.capture() else { return nil }
            if let s = await snapshot { shot.context = ScreenContext.describe(s, shot: shot) }
            Log.write("capture \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms, \(shot.jpeg.count / 1024) KB, context \(shot.context.count) chars")
            return shot
        }
    }

    private func ensureReady() -> Bool {
        if settings.isReady { return true }
        openSettings?()
        return false
    }
}
