import AppKit
import SwiftUI
import Combine

@main
@MainActor
enum PeekMain {
    static func main() {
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
    private var settingsWindow: NSWindow?
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ note: Notification) {
        let panel = AssistantPanel(content: AssistantView(a: assistant, listener: assistant.listener, settings: Settings.shared))
        panel.onEscape = { [weak assistant] in assistant?.escape() }
        assistant.panel = panel
        assistant.openSettings = { [weak self] in self?.showSettings() }

        setUpStatusItem()
        Settings.shared.$hotkey
            .sink { [weak self] preset in self?.register(preset) }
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
                ClaudeCode.shared.prewarm(model: cfg.model, path: cfg.cliPath ?? "")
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
                for try await chunk in LLMClient.stream(cfg, system: ReplyParser.systemPrompt(shot: shot), messages: [ChatMessage(role: "user", text: question, imageJPEG: shot?.jpeg)], shot: shot) {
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
