import AppKit
import SwiftUI
import Combine

@main
@MainActor
enum PeekMain {
    static func main() {
        if let i = CommandLine.arguments.firstIndex(of: "--do") {
            CLI.task(CommandLine.arguments[(i + 1)...].joined(separator: " "))
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--ask") {
            CLI.run(Array(CommandLine.arguments[(i + 1)...]))
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let assistant = Assistant()
    private var statusItem: NSStatusItem!
    private var hotkey: HotKey?
    private let fnKey = FnKey()
    private var settingsWindow: NSWindow?
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ note: Notification) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        Log.write("launch Peek \(version) at \(Bundle.main.bundlePath) trusted=\(Executor.isTrusted) screen=\(CGPreflightScreenCaptureAccess())")
        let panel = AssistantPanel(content: AssistantView(a: assistant, listener: assistant.listener, settings: Settings.shared))
        panel.onEscape = { [weak assistant] in assistant?.escape() }
        assistant.panel = panel
        assistant.openSettings = { [weak self] in self?.showSettings() }

        setUpStatusItem()
        Settings.shared.$hotkey
            .sink { [weak self] preset in self?.register(preset) }
            .store(in: &bag)

        // Always listening: each finished sentence goes to the assistant,
        // which decides whether it's a command.
        assistant.listener.onUtterance = { [weak self] text in self?.assistant.heard(text) }
        Settings.shared.$voiceMode
            .sink { [weak self] mode in self?.applyVoiceMode(mode) }
            .store(in: &bag)
        // Show Peek beside the cursor while it listens.
        assistant.listener.$continuous
            .combineLatest(Settings.shared.$showBuddy)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.assistant.refreshBuddy() }
            .store(in: &bag)
        Settings.shared.$speechLanguage
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.assistant.listener.restart() }
            }
            .store(in: &bag)
        LoginItem.apply(Settings.shared.openAtLogin)
        // Learn the names you use (browser history) off the main thread.
        Task.detached(priority: .utility) { _ = SpeechFix.sites }

        fnKey.onDown = { [weak self] in self?.assistant.fnDown() }
        fnKey.onUp = { [weak self] in self?.assistant.fnUp() }
        fnKey.onCancel = { [weak self] in self?.assistant.fnCancel() }
        Settings.shared.$fnToTalk
            .sink { [weak self] on in
                guard let self else { return }
                if on {
                    // Watching fn system-wide needs Accessibility; ask once.
                    if !Executor.isTrusted { Executor.requestTrust() }
                    self.fnKey.start()
                } else {
                    self.fnKey.stop()
                }
            }
            .store(in: &bag)
        // Global monitors added before Accessibility is granted never fire,
        // so re-arm fn once the user allows it.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .merge(with: Timer.publish(every: 3, on: .main, in: .common).autoconnect().map { _ in Notification(name: .init("tick")) })
            .sink { [weak self] _ in self?.rearmFnIfNeeded() }
            .store(in: &bag)

        // Warm the slow first-time paths so the first question is as fast as the tenth.
        Task.detached(priority: .utility) { await ScreenGrabber.shared.prewarm() }
        // Re-warm whenever the provider or model changes (for Claude Code this
        // starts a waiting CLI process).
        Settings.shared.objectWillChange
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { Settings.shared.warm() }
            .store(in: &bag)
        Settings.shared.warm()
        _ = panel.contentView?.fittingSize   // lays out the SwiftUI tree once, off the hot path

        if !Settings.shared.isReady { showSettings() }
        if Settings.shared.sendScreen, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }

    private var fnArmedTrusted = Executor.isTrusted
    private func rearmFnIfNeeded() {
        let trusted = Executor.isTrusted
        if trusted != fnArmedTrusted { Log.write("accessibility trusted changed to \(trusted)") }
        if trusted, !fnArmedTrusted, Settings.shared.fnToTalk { fnKey.start() }
        fnArmedTrusted = trusted
    }

    private func applyVoiceMode(_ mode: VoiceMode) {
        let listener = assistant.listener
        switch mode {
        case .always:
            Task {
                guard await Listener.requestPermissions() else {
                    Log.write("always listening needs Microphone and Speech Recognition access")
                    return
                }
                await listener.warmUp()
                listener.startContinuous()
            }
        case .holdFn:
            listener.stopContinuous()
            Task { await listener.warmUp() }
        }
        updateStatusIcon(mode)
    }

    private func updateStatusIcon(_ mode: VoiceMode) {
        statusItem.button?.image = NSImage(systemSymbolName: mode == .always ? "waveform.circle" : "cursorarrow.rays",
                                           accessibilityDescription: "Peek")
        if let item = statusItem.menu?.item(withTag: 7) { item.state = mode == .always ? .on : .off }
    }

    @objc private func toggleListening() {
        Settings.shared.voiceMode = Settings.shared.voiceMode == .always ? .holdFn : .always
    }

    func applicationWillTerminate(_ note: Notification) {
        ClaudeCode.shared.shutdown()
    }

    private func register(_ preset: HotkeyPreset) {
        hotkey = nil
        let hk = HotKey(keyCode: preset.keyCode, modifiers: preset.modifiers)
        hk.onDown = { [weak self] in self?.assistant.hotkeyDown() }
        hk.onUp = { [weak self] in self?.assistant.hotkeyUp() }
        hotkey = hk
        if let item = statusItem.menu?.item(at: 0) { item.title = "Ask Peek  (\(preset.label))" }
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Peek")
        let menu = NSMenu()
        menu.addItem(withTitle: "Ask Peek", action: #selector(ask), keyEquivalent: "").target = self
        let listen = NSMenuItem(title: "Always listening", action: #selector(toggleListening), keyEquivalent: "")
        listen.target = self
        listen.tag = 7
        menu.addItem(listen)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Quit Peek", action: #selector(quit), keyEquivalent: "q").target = self
        statusItem.menu = menu
    }

    @objc private func ask() { assistant.showForTyping() }
    @objc private func openSettingsAction() { showSettings() }
    @objc private func quit() { NSApp.terminate(nil) }

    func showSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(settings: Settings.shared))
            let w = NSWindow(contentViewController: host)
            w.title = "Peek Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

/// `Peek --ask [--provider p] [--model m] [--no-screen] "question"` runs the
/// same pipeline as the panel and prints timings. Handy for benchmarking
/// providers against each other.
@MainActor
enum CLI {
    static func run(_ args: [String]) {
        var a = args
        func take(_ flag: String) -> String? {
            guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
            let v = a[i + 1]; a.removeSubrange(i...i + 1); return v
        }
        let s = Settings.shared
        let provider = take("--provider").flatMap(ProviderID.init(rawValue:)) ?? s.provider
        let model = take("--model")
        var screen = s.sendScreen
        if let i = a.firstIndex(of: "--no-screen") { a.remove(at: i); screen = false }
        if a.first == "--bench-capture" {
            Task {
                await ScreenGrabber.shared.prewarm()
                for i in 1...5 {
                    let t = CFAbsoluteTimeGetCurrent()
                    let shot = try? await ScreenGrabber.shared.capture()
                    print("capture \(i): \(Int((CFAbsoluteTimeGetCurrent() - t) * 1000)) ms, \((shot?.jpeg.count ?? 0) / 1024) KB")
                }
                exit(0)
            }
            RunLoop.main.run()
        }
        let question = a.joined(separator: " ")
        guard let cfg = s.snapshot(for: provider, screen: screen, model: model), !question.isEmpty else {
            print("usage: Peek --ask [--provider p] [--model m] [--no-screen] question"); exit(2)
        }

        Task {
            if cfg.vision { await ScreenGrabber.shared.prewarm() } // the app does this at launch
            if cfg.provider == .claudeCode {
                ClaudeCode.shared.prewarm(model: cfg.model, path: cfg.cliPath ?? "", system: ReplyParser.systemPrompt(agent: false))
                try? await Task.sleep(nanoseconds: 2_000_000_000) // in the app this happens long before you ask
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            func ms() -> Int { Int((CFAbsoluteTimeGetCurrent() - t0) * 1000) }
            var shot: Shot?
            if cfg.vision {
                do { shot = try await ScreenGrabber.shared.capture(); print("[screenshot \(shot!.width)x\(shot!.height), \(shot!.jpeg.count / 1024) KB in \(ms()) ms]") }
                catch { print("[no screenshot: \(error.localizedDescription)]") }
            }
            let t1 = CFAbsoluteTimeGetCurrent()
            var raw = ""
            var first: Int?
            do {
                for try await chunk in LLMClient.stream(cfg, system: ReplyParser.systemPrompt(agent: false), messages: [ChatMessage(role: "user", text: (shot.map { "(Screenshot attached: \($0.width)x\($0.height) pixels.)\n" } ?? "") + question, imageJPEG: shot?.jpeg)], shot: shot) {
                    if first == nil { first = Int((CFAbsoluteTimeGetCurrent() - t1) * 1000) }
                    raw += chunk
                    print(chunk, terminator: ""); fflush(stdout)
                }
                let parsed = ReplyParser.parse(raw)
                print("\n---\n\(cfg.provider.name) \(cfg.model): first token \(first ?? -1) ms, total \(Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)) ms")
                if let p = parsed.point, let shot { print("point: \(p.label) at image (\(Int(p.x)),\(Int(p.y))) -> screen \(shot.screenPoint(x: p.x, y: p.y))") }
                print("display: \(parsed.display)")
                exit(0)
            } catch {
                print("\nerror: \(error.localizedDescription)"); exit(1)
            }
        }
        RunLoop.main.run()
    }
}

extension CLI {
    /// `Peek --do "task"` runs the full task loop (screenshot, actions, new
    /// screenshot...) with actions allowed for this run only, and prints each step.
    static func task(_ text: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let a = Assistant()
        a.panel = AssistantPanel(content: EmptyView())
        a.allowForThisRun = true
        Task {
            await ScreenGrabber.shared.prewarm()
            Settings.shared.warm()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let t0 = CFAbsoluteTimeGetCurrent()
            a.query = text
            a.submit()
            var last = ""
            while true {
                try? await Task.sleep(nanoseconds: 50_000_000)
                let now: String
                switch a.phase {
                case let .acting(s): now = "step: \(s)"
                case .thinking: now = "thinking"
                case .streaming: now = "says: \(a.reply)"
                case let .error(m): print("error: \(m)"); exit(1)
                case .done:
                    print("done in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms: \(a.reply)")
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    exit(0)
                default: now = last
                }
                if now != last, !now.hasPrefix("says:") || a.phase != .streaming || true {
                    if now != last && !(now.hasPrefix("says:") && last.hasPrefix("says:")) { print(String(format: "%6.1fs  ", CFAbsoluteTimeGetCurrent() - t0) + now) }
                    last = now
                }
            }
        }
        app.run()
    }
}
