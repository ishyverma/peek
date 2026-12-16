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

    @Published var phase: Phase = .idle {
        didSet {
            // A spoken command that fails: say why in the bar, where there's room.
            if case .error = phase, fromVoice, oldValue != phase {
                overlay.hide()
                if panel != nil, !panel.isVisible { panel.present(focus: false) }
            }
        }
    }
    @Published var query = ""
    @Published var reply = ""
    @Published var total: Int?
    @Published var focusToken = 0
    @Published var steps = 0
    /// True when the answer is shown in a bubble at the thing it's about.
    @Published var replyIsOnPointer = false
    @Published var needsScreenPermission = false

    /// What Peek is doing and has done for the current command, shown under the bar.
    struct StepLine: Identifiable, Equatable {
        enum State { case running, done, failed }
        let id = UUID()
        var text: String
        var state: State = .running
        var ms: Int?
        let started = Date()
    }
    @Published var lines: [StepLine] = []
    /// A sentence said while Peek was busy, run when it finishes.
    private var queued: String?
    /// Push-to-talk (fn held, not always-listening) is in progress.
    private var pushActive = false
    /// Earlier commands are only remembered for a short while, so a new
    /// command isn't answered with the context of an old one.
    private var lastFinished = Date.distantPast
    private var lastAction = ""
    /// The current command came from always-listening, not a key or typing.
    private var overheard = false
    /// fn is held in always-listening mode: the next sentence is a command for sure.
    private var forced = false
    /// "Peek" was said on its own: the next sentence is the command.
    private var awaitingCommandUntil = Date.distantPast
    private var panelWasVisible = false
    /// The bar is showing a live transcript that may not be a command.
    private var hearingShown = false
    /// The current command was spoken: progress and the answer show beside
    /// the cursor, not in the bar.
    private var fromVoice = false
    /// What was said nearby lately that wasn't a command, so the model can
    /// tell a chat with a friend from a request ("open it" after "check my site").
    private var ambient: [(when: Date, text: String)] = []
    /// What was already opened while the user was still speaking.
    private var liveDone: [LiveIntent.Target] = []
    private var liveWork: DispatchWorkItem?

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

    @discardableResult
    private func line(_ text: String) -> UUID {
        let l = StepLine(text: text)
        lines.append(l)
        return l.id
    }

    private func finish(_ id: UUID, ok: Bool = true, text: String? = nil) {
        guard let i = lines.firstIndex(where: { $0.id == id }) else { return }
        lines[i].state = ok ? .done : .failed
        lines[i].ms = Int(Date().timeIntervalSince(lines[i].started) * 1000)
        if let text { lines[i].text = text }
    }

    private let holdThreshold = 0.22
    private let maxSteps = 20

    init() {
        // What you say appears as you say it: beside the cursor, or in the bar if it's open.
        listener.$transcript
            .sink { [weak self] t in
                guard let self, !t.isEmpty else { return }
                let shown = SpeechFix.normalizeSpoken(t.trimmingCharacters(in: .whitespacesAndNewlines))
                self.considerLive(shown)
                if self.phase == .listening {
                    self.query = shown
                    if self.useBuddy { self.overlay.listen(shown) }
                    return
                }
                // Always listening: show what's being said as it's said.
                guard self.listener.continuous, !self.isBusy else { return }
                let letters = t.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
                guard letters >= 2 else { return }
                self.hearingShown = true
                let text = shown.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if self.useBuddy {
                    // Don't caption a video's dialogue; show it once "Peek" is heard.
                    if self.settings.requireWakeWord, Self.afterWake(text) == nil { return }
                    self.overlay.hear(text)
                } else {
                    self.query = text
                    if !self.panel.isVisible { self.panelWasVisible = false; self.panel.present(focus: false) }
                }
            }
            .store(in: &bag)
        listener.$level
            .sink { [weak self] l in self?.overlay.level = l }
            .store(in: &bag)
        overlay.onStop = { [weak self] in self?.escape() }
    }

    // MARK: Acting while you speak

    /// Looks at the words so far and opens what's plainly asked for right away.
    private func considerLive(_ raw: String) {
        liveWork?.cancel()
        if ProcessInfo.processInfo.environment["PEEK_DEBUG_LIVE"] != nil || UserDefaults.standard.bool(forKey: "debugLive") { Log.write("partial: \(raw)") }
        guard !isBusy, settings.agentMode == .always || allowForThisRun else { return }
        var text = raw
        var invited = phase == .listening
        if let rest = Self.afterWake(text) { text = rest; invited = true }
        if !invited && (settings.requireWakeWord || !listener.continuous) { return }
        let parts = LiveIntent.clauses(text)
        guard !parts.isEmpty else { return }
        for (i, clause) in parts.enumerated() {
            // Overheard speech: only a sentence that starts with an order counts.
            if !invited && i > 0 && liveDone.isEmpty { return }
            guard let target = LiveIntent.target(of: clause, anywhere: invited), !liveDone.contains(target) else { continue }
            if i < parts.count - 1 {
                actLive(target) // more words came after it: the clause is finished
            } else {
                // The last clause may still be growing ("open Note" → "open Notion"): wait for a beat of stillness.
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.isBusy, LiveIntent.target(of: clause, anywhere: invited) == target, !self.liveDone.contains(target) else { return }
                    self.actLive(target)
                }
                liveWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
            }
        }
    }

    private func actLive(_ target: LiveIntent.Target) {
        liveDone.append(target)
        Log.write("live: \(target.done) while still listening")
        if useBuddy, phase == .listening || hearingShown { overlay.listen(target.done + "…") }
        Task.detached(priority: .userInitiated) {
            switch target {
            case let .app(a): await Executor.open(app: a)
            case let .url(u): await Executor.open(url: u)
            }
        }
    }

    /// When the sentence ends: what's left for the model, or nil if it was all done already.
    private func afterLive(_ text: String) -> String? {
        let done = liveDone
        let rest = LiveIntent.clauses(Self.afterWake(text) ?? text).filter { c in
            if let t = LiveIntent.target(of: c, anywhere: true), done.contains(t) { return false }
            return c.split(separator: " ").contains { !Self.filler.contains($0.lowercased()) }
        }
        return rest.isEmpty ? nil : text
    }

    /// Voice shows beside the cursor (Settings › Show Peek beside the cursor).
    var useBuddy: Bool { settings.showBuddy }

    /// Keeps the blob by the cursor while Peek is listening all the time.
    func refreshBuddy() {
        overlay.stayVisible = settings.showBuddy && listener.continuous
    }

    /// Shows that Peek is taking a command: by the cursor, or in the bar.
    private func showListening(_ text: String = "") {
        if useBuddy {
            overlay.listen(text)
        } else {
            panel.present(focus: false)
        }
    }

    /// Lines said nearby in the last minute, oldest first.
    private func recentNearby() -> String {
        ambient.removeAll { Date().timeIntervalSince($0.when) > 60 }
        guard !ambient.isEmpty else { return "" }
        return "Said nearby just before (not commands, context only): " + ambient.suffix(5).map { "\"\($0.text)\"" }.joined(separator: " / ") + "\n"
    }

    private func remember(_ text: String) {
        ambient.append((Date(), text))
        if ambient.count > 12 { ambient.removeFirst(ambient.count - 12) }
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
        if listener.continuous {
            // Already listening: holding fn just means "this one's for you".
            if isBusy { stop(message: nil) }
            forced = true
            listener.resetUtterance()
            prepare()
            phase = .listening
            showListening()
            return
        }
        keyHeld = true
        if isBusy { stop(message: nil) }
        prepare()
        scheduleListening(after: 0.15)
    }

    func fnUp() {
        if listener.continuous {
            // Released: that's the end of the sentence, no need to wait for a pause.
            if forced, phase == .listening {
                listener.endUtteranceNow()
                // Nothing was said: stop waiting.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, self.forced, self.phase == .listening else { return }
                    self.forced = false
                    self.phase = .idle
                    self.overlay.hide()
                }
            }
            return
        }
        keyHeld = false
        holdWork?.cancel()
        if phase == .listening { Task { await finishListening() } }
    }

    /// fn was used for a shortcut (fn+arrow...), not for talking.
    func fnCancel() {
        keyHeld = false
        pushActive = false
        holdWork?.cancel()
        if phase == .listening {
            Task { _ = await listener.stop() }
            phase = .idle
            overlay.hide()
        }
    }

    // MARK: Always listening

    private static let stopWords: Set<String> = ["stop", "cancel", "stop it", "peek stop", "wait", "hold on", "never mind",
                                                  "ruko", "ruk", "ruk jao", "bas", "band karo", "rehne do", "रुको", "बस"]
    private static let names = "peek|peak|peag|peeg|peke|pique|piek|pik|beak|पीक|पिक"
    /// "Peek, ..." at the start of a sentence (also "hey Peak", "okay, peek", "che peek").
    private static let wake = try! NSRegularExpression(
        pattern: #"^\s*(hey|hi|ok|okay|che|hay|he|a|ay|are|arre|arey|अरे|हे)?[\s,]*("# + names + #")(?=$|[\s,.!:?])[\s,.!:?]*"#,
        options: [.caseInsensitive])
    /// "... hey Peek, open YouTube" in the middle of talking to someone. A
    /// greeting is required here, so "a sneak peek" doesn't count.
    private static let midWake = try! NSRegularExpression(
        pattern: #"(?:^|\b)(hey|ok|okay|hi|arre|arey|अरे)[\s,]+("# + names + #"|p|pi|pee|bee)(?=$|[\s,.!:?])[\s,.!:?]*"#,
        options: [.caseInsensitive])

    /// The command after a wake word, if there is one.
    static func afterWake(_ text: String) -> String? {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        guard let m = wake.firstMatch(in: text, range: all) ?? midWake.firstMatch(in: text, range: all) else { return nil }
        return ns.substring(from: m.range.location + m.range.length)
    }
    private static let commandStarts: Set<String> = [
        "open", "close", "quit", "search", "find", "play", "pause", "go", "click", "type", "write", "draw",
        "show", "scroll", "send", "create", "make", "start", "turn", "switch", "move", "save", "copy", "paste",
        "delete", "add", "set", "change", "launch", "run", "take", "look", "read", "tell", "explain", "where",
        "what", "how", "which", "who", "why", "can", "could", "please", "help", "select", "zoom", "mute",
        "share", "download", "upload", "reply", "message", "call", "book", "check", "summarize", "translate",
        "i", "let's", "lets", "new", "next", "back", "refresh", "reload", "maximize", "minimize", "put",
    ]

    private static let filler: Set<String> = ["okay", "ok", "so", "um", "uh", "hmm", "yeah", "yes", "no",
                                               "you know", "and", "alright", "right", "well", "like", "hey"]
    private static let singleWordCommands: Set<String> = ["like", "stop", "back", "next", "play", "pause",
                                                          "scroll", "refresh", "reload", "close", "undo", "enter", "send"]

    /// A finished sentence from the always-on microphone.
    func heard(_ raw: String) {
        // Noise sometimes comes through as just punctuation.
        guard raw.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 2 else { return }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var text = SpeechFix.correct(raw.trimmingCharacters(in: trimSet))
        var woke = false
        if let rest = Self.afterWake(text) {
            woke = true
            text = rest.trimmingCharacters(in: trimSet)
        }
        let lower = text.lowercased()
        let words = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)

        if isBusy {
            if Self.stopWords.contains(lower) || (woke && lower.hasPrefix("stop")) {
                stop(message: "Stopped.")
            } else if words.count >= 2 {
                queued = raw // run it when the current task finishes
                Log.write("queued while busy: \(raw)")
            }
            return
        }
        if pushActive { return }

        if woke, text.isEmpty {
            // "Peek" on its own: show the bar and take the next sentence.
            awaitingCommandUntil = Date().addingTimeInterval(8)
            phase = .listening
            query = ""
            prepare()
            showListening("Listening…")
            return
        }

        let invited = forced || woke || Date() < awaitingCommandUntil
        let meaningful = words.filter { !Self.filler.contains($0) }
        let worthAsking = meaningful.count >= 2 || (meaningful.count == 1 && Self.singleWordCommands.contains(meaningful[0]))
        guard invited || (!settings.requireWakeWord && worthAsking) else {
            Log.write("skipped: \(raw)")
            remember(text)
            liveDone = []
            dropHearing()
            return
        }
        forced = false
        awaitingCommandUntil = .distantPast
        query = text
        if shotTask == nil { startCapture() }
        settings.warm()
        fromVoice = !panel.isVisible || hearingShown
        submit(overheard: !invited, spoken: true)
    }

    /// Hides a live transcript that turned out not to be a command.
    private func dropHearing() {
        guard hearingShown else { return }
        hearingShown = false
        if useBuddy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, !self.isBusy, self.phase != .listening else { return }
                self.overlay.hide()
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, !self.isBusy, self.phase != .listening else { return }
            self.query = ""
            if !self.panelWasVisible, self.reply.isEmpty || self.phase == .idle { self.panel.hide(restoreFocus: false) }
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
        if listener.continuous {
            forced = true
            listener.resetUtterance()
            query = ""
            phase = .listening
            if panel.isVisible { panel.present(focus: false) } else { showListening() }
            return
        }
        pushActive = true
        if isBusy { stop(message: nil) }
        query = ""
        reply = ""
        phase = .listening
        if panel.isVisible { panel.present(focus: false) } else { showListening() }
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
        if listener.continuous { return } // the sentence arrives through heard()
        let text = await listener.stop()
        pushActive = false
        Log.write("heard: \"\(text)\"")
        if !text.isEmpty { query = SpeechFix.correct(text) }
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { phase = .idle; overlay.hide(); return }
        fromVoice = !panel.isVisible
        submit(overheard: false, spoken: true)
    }

    /// Typed in the bar.
    func submit() {
        fromVoice = false
        submit(overheard: false)
    }

    private var spoken = false

    private func submit(overheard: Bool, spoken: Bool = false) {
        liveWork?.cancel()
        alreadyDone = ""
        if !liveDone.isEmpty {
            let done = liveDone
            liveDone = []
            let summary = done.map(\.done).joined(separator: ", ")
            guard afterLive(query) != nil else {
                // Everything asked was opened while the user spoke: nothing left to ask the model.
                Log.write("all done live: \(summary)")
                reply = summary + "."
                phase = .done
                query = ""
                if fromVoice && useBuddy { overlay.show(at: nil, text: reply); overlay.hide(after: 2.5) }
                return
            }
            alreadyDone = "Already done while the user was speaking: \(summary). It's open on screen now; don't open it again, carry on with the rest.\n"
            // The screen changed: look again once the app has come up.
            shotTask = settings.visionEnabled ? Task { [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                return await self?.captureTask().value
            } : nil
        }
        self.overheard = overheard
        self.spoken = spoken || overheard
        // If the bar only opened to show a live transcript, it counts as closed.
        if !hearingShown { panelWasVisible = panel.isVisible }
        hearingShown = false
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, settings.snapshot() != nil else { return }
        stop(message: nil)
        reply = ""
        total = nil
        steps = 0
        lines.removeAll()
        replyIsOnPointer = false
        phase = .thinking
        if fromVoice && useBuddy { overlay.think(text) }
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
        var searches = 0

        for step in 0..<maxSteps {
            let looking = line(step == 0 ? "Looking at the screen" : "Checking the screen")
            let shot = await pendingShot?.value
            if Task.isCancelled { return }
            finish(looking, ok: shot != nil || pendingShot == nil)
            if let shot { listener.updateContext(shot.words) }
            if pendingShot != nil, shot == nil {
                Log.write("screenshot failed, screen recording allowed=\(CGPreflightScreenCaptureAccess())")
                CGRequestScreenCaptureAccess()
                phase = .error("Peek can't see your screen. Turn Peek on in System Settings › Privacy & Security › Screen & System Audio Recording, then ask again.")
                needsScreenPermission = true
                return
            }
            var text = shot == nil && step == 0 ? commandLabel() + turn : turn
            if let shot {
                text = "(Screenshot attached: \(shot.width)x\(shot.height) pixels.)\n\(shot.context)\n" + (step == 0 ? commandLabel() : "") + text
            }
            let stepStart = CFAbsoluteTimeGetCurrent()
            var firstToken: Int?
            let msgs = history + [ChatMessage(role: "user", text: text, imageJPEG: shot?.jpeg)]

            var raw = ""
            var pointed = false
            let number = steps + 1
            let thinking = line("Thinking")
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
                    } else if fromVoice, useBuddy, !p.display.isEmpty, p.actions.isEmpty, !raw.contains("[IGNORE") {
                        overlay.show(at: nil, text: p.display)
                    }
                }
            } catch is CancellationError { return
            } catch let e as URLError where e.code == .cancelled { return
            } catch {
                finish(thinking, ok: false)
                Log.write("model error: \(error.localizedDescription)")
                phase = .error(error.localizedDescription)
                overlay.hide()
                return
            }
            if Task.isCancelled { return }

            let parsed = ReplyParser.parse(raw)
            finish(thinking)
            if parsed.actions.contains(.ignore) {
                Log.write("ignored (not meant for Peek): \(question)")
                remember(question)
                phase = .idle
                reply = ""
                query = ""
                lines.removeAll()
                overlay.hide()
                if !panelWasVisible { panel.hide(restoreFocus: false) }
                runQueued()
                return
            }
            Log.write("step \(step + 1): first token \(firstToken ?? -1) ms, model \(Int((CFAbsoluteTimeGetCurrent() - stepStart) * 1000)) ms, \(parsed.actions.count) actions: \(raw.replacingOccurrences(of: "\n", with: " ").prefix(300))")
            if reply.isEmpty, let pt = parsed.point { reply = pt.label.isEmpty ? "Right here." : "Here: \(pt.label)." }
            history.append(ChatMessage(role: "user", text: turn))
            history.append(ChatMessage(role: "assistant", text: raw))

            // A web lookup: read the results, then think again with them.
            if let q = parsed.actions.lazy.compactMap({ if case let .search(q) = $0 { return q } else { return nil } }).first,
               searches < 2, step < maxSteps - 1 {
                searches += 1
                let doing = line("Searching the web: \(q)")
                phase = .acting("Searching the web")
                if fromVoice && useBuddy { overlay.think("Searching: \(q)") }
                let found = await WebSearch.lookup(q)
                if Task.isCancelled { return }
                finish(doing)
                reply = ""
                pendingShot = settings.visionEnabled ? captureTask() : nil
                turn = found + "\n\nNow carry on with the original command (\"\(question)\") using what you found."
                continue
            }

            let actions = parsed.actions.filter { if case .search = $0 { return false }; return $0 != .done && $0 != .ignore }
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
            if !useBuddy { overlay.hide() }
            let bubble = ""

            watchForEscape(true)
            let before = await ScreenGrabber.shared.thumbnail()
            let urlBefore = ScreenContext.page()?.url
            for action in actions {
                if Task.isCancelled { return }
                phase = .acting(Executor.describe(action))
                lastAction = Executor.describe(action)
                if useBuddy { await overlay.work(at: target(of: action, shot), text: Executor.describe(action)) }
                if Task.isCancelled { return }
                let doing = line(Executor.describe(action))
                await perform(action, shot: shot, bubble: bubble)
                finish(doing)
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
            let opensPage = actions.contains { if case .url = $0 { return true }; return false }
            let waiting = line(opensPage ? "Waiting for the page" : "Waiting for the screen")
            if useBuddy { overlay.caption(opensPage ? "Waiting for the page" : lastAction) }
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
            finish(waiting)
            Log.write("settled in \(Int(waited * 1000)) ms")
            pendingShot = captureTask()
            turn = "Done. Here is the screen now. If the task is complete, reply with one short sentence and [DONE]. Otherwise continue with the next actions."
        }
        finishUp(start: start)
    }

    /// Where an action happens on screen, for the blob to fly to.
    private func target(of a: ReplyParser.Action, _ shot: Shot?) -> CGPoint? {
        guard let shot else { return nil }
        switch a {
        case let .click(x, y, _, _, _), let .scroll(x, y, _), let .drag(x, y, _, _): return shot.screenPoint(x: x, y: y)
        default: return nil
        }
    }

    /// How the first message of a command is introduced to the model.
    private var alreadyDone = ""

    private func commandLabel() -> String {
        alreadyDone + commandIntro()
    }

    private func commandIntro() -> String {
        if overheard {
            // A browser keeps the speakers open even when paused, so this is only a hint.
            let audio = AudioOutput.isPlaying ? "Sound may be playing on this Mac, so this could be a video or call. " : ""
            return recentNearby() + audio + "Overheard by the always-on microphone (speech to text, names may be misheard): "
        }
        if spoken { return recentNearby() + "Spoken command (speech to text, names may be misheard): " }
        return "Command: "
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
        case .done, .ignore, .search: break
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
        if fromVoice && useBuddy {
            // The answer stays by the cursor (or at the thing it's about) long enough to read.
            let words = reply.split(separator: " ").count
            let readFor = min(14, max(3.5, Double(words) * 0.32))
            if case .error = phase { overlay.show(at: nil, text: reply.isEmpty ? "Something went wrong." : reply) }
            else if !replyIsOnPointer { overlay.show(at: nil, text: reply) }
            overlay.hide(after: replyIsOnPointer ? 12 : readFor)
            ambient.removeAll()
        } else {
            if replyIsOnPointer {
                overlay.hide(after: 12)
            } else {
                overlay.hide(after: steps > 0 ? 1.2 : 0)
            }
            if !panel.isVisible { panel.present(focus: false) }
        }
        runQueued()
    }

    /// Runs a sentence that was said while Peek was busy.
    private func runQueued() {
        guard let q = queued else { return }
        queued = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.heard(q) }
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
            overlay.hide()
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
        for i in lines.indices where lines[i].state == .running { lines[i].state = .failed }
        if let message {
            reply = message
            replyIsOnPointer = false
            phase = .done
            if fromVoice && useBuddy {
                overlay.show(at: nil, text: message)
                overlay.hide(after: 2.5)
            }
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
            if let s = await snapshot {
                shot.context = ScreenContext.describe(s, shot: shot)
                shot.words = Array(Set([s.app, s.window] + s.elements.map(\.label))).filter { !$0.isEmpty && $0.count < 40 }
            }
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
