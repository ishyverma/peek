import SwiftUI
import AVFoundation
import Speech

struct SettingsView: View {
    @ObservedObject var settings: Settings
    @StateObject private var vm = SettingsVM()

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $settings.provider) {
                    ForEach(ProviderID.allCases) { Text($0.name).tag($0) }
                }
                if settings.provider.needsKey || settings.provider == .custom {
                    LabeledContent("API key") {
                        HStack {
                            SecureField("Paste your key", text: $vm.keyDraft)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(saveKey)
                            Button("Save", action: saveKey)
                                .disabled(vm.keyDraft == settings.key(for: settings.provider))
                        }
                    }
                }
                TextField("Model", text: Binding(get: { settings.model }, set: { settings.model = $0 }),
                          prompt: Text(settings.provider.defaultModel))
                if settings.provider == .claudeCode {
                    TextField("claude CLI path", text: $settings.cliPath,
                              prompt: Text(ClaudeCode.detectPath() ?? "Not found. Install Claude Code."))
                } else {
                    TextField("Base URL", text: Binding(get: { settings.baseURL }, set: { settings.baseURL = $0 }),
                              prompt: Text(settings.provider.baseURL))
                }
                if settings.provider == .custom {
                    Toggle("Model accepts images", isOn: $settings.customVision)
                }
                HStack {
                    if let url = settings.provider.keyURL {
                        Link(settings.provider == .ollama ? "Get Ollama" : settings.provider == .claudeCode ? "Get Claude Code" : "Get a key", destination: url)
                            .font(.callout)
                    }
                    Spacer()
                    if let testResult = vm.testResult {
                        Text(testResult).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            .lineLimit(2).textSelection(.enabled)
                    }
                    Button(vm.testing ? "Testing…" : "Test", action: test).disabled(vm.testing)
                }
            } header: {
                Text("Model")
            } footer: {
                if settings.provider == .claudeCode {
                    Text("Uses the Claude Code CLI on this Mac, billed to your Claude Pro or Max plan. No API key. Run `claude` in Terminal once to sign in. Models: sonnet (best for doing tasks), haiku (fastest answers), opus.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !settings.provider.vision && settings.provider != .custom {
                    Text("This provider's default model can't see images. Peek will answer without the screenshot.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Listen", selection: $settings.voiceMode) {
                    ForEach(VoiceMode.allCases) { Text($0.label).tag($0) }
                }
                if settings.voiceMode == .always {
                    Toggle("Only act when I say \u{201C}Peek\u{201D} first", isOn: $settings.requireWakeWord)
                }
                Toggle("Hold fn to talk", isOn: $settings.fnToTalk)
                Picker("Let Peek use your computer", selection: $settings.agentMode) {
                    ForEach(AgentMode.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Voice and actions")
            } footer: {
                Text("Always listening: just say what you want (\u{201C}open YouTube in Brave and play a lofi mix\u{201D}). While a video or music is playing, start with \u{201C}Peek\u{201D} so Peek doesn't act on what it hears. Say \u{201C}stop\u{201D} to stop. Speech is turned into text on this Mac. If fn opens the emoji picker, set System Settings › Keyboard › \u{201C}Press fn key to\u{201D} to Do Nothing.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Language", selection: $settings.speechLanguage) {
                    ForEach(SpeechLanguage.options, id: \.id) { o in
                        Text(o.id.isEmpty ? "Automatic (\(SpeechLanguage.options.first { $0.id == SpeechLanguage.automatic() }?.label ?? SpeechLanguage.automatic()))" : o.label).tag(o.id)
                    }
                }
                TextField("Names Peek should know", text: $settings.customWords, prompt: Text("perch.vercel.app, Excalidraw, Riya"), axis: .vertical)
                    .lineLimit(1...4)
                Toggle("Learn site names from my browser history", isOn: $settings.learnSites)
                Toggle("Show Peek beside the cursor", isOn: $settings.showBuddy)
            } header: {
                Text("Speech")
            } footer: {
                Text("Hinglish understands Hindi, English and both mixed in one sentence. Peek fixes names it mishears (\u{201C}perch dot versal dot app\u{201D} becomes perch.vercel.app) using the names above and the 60 sites you visit most in Brave, Chrome, Arc or Edge. That list is read on this Mac and sent to your model as hints with each command.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Behavior") {
                Picker("Shortcut", selection: $settings.hotkey) {
                    ForEach(HotkeyPreset.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Send a screenshot with each question", isOn: $settings.sendScreen)
                Toggle("Open Peek when I log in", isOn: $settings.openAtLogin)
                Text("Tap the shortcut to type. Hold it to talk, release to send.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Permissions") {
                PermRow(title: "Accessibility (fn key, actions)", granted: vm.perms.accessibility) {
                    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                    open("Privacy_Accessibility")
                }
                PermRow(title: "Screen Recording", granted: vm.perms.screen) {
                    CGRequestScreenCaptureAccess()
                    open("Privacy_ScreenCapture")
                }
                PermRow(title: "Microphone", granted: vm.perms.mic) {
                    Task { _ = await AVCaptureDevice.requestAccess(for: .audio); vm.perms = Perms.read() }
                }
                PermRow(title: "Speech Recognition", granted: vm.perms.speech) {
                    SFSpeechRecognizer.requestAuthorization { _ in Task { @MainActor in vm.perms = Perms.read() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { vm.keyDraft = settings.key(for: settings.provider); vm.perms = Perms.read() }
        .onChange(of: settings.provider) { _, p in vm.keyDraft = settings.key(for: p); vm.testResult = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            vm.perms = Perms.read()
        }
    }

    private func saveKey() { settings.setKey(vm.keyDraft, for: settings.provider) }

    private func test() {
        if vm.keyDraft != settings.key(for: settings.provider) { saveKey() }
        guard let cfg = settings.snapshot() else { vm.testResult = "Base URL is not valid"; return }
        vm.testing = true
        vm.testResult = nil
        let start = CFAbsoluteTimeGetCurrent()
        Task {
            var first: Int?
            var text = ""
            do {
                for try await chunk in LLMClient.stream(cfg, system: "Reply with one short word.", messages: [ChatMessage(role: "user", text: "Say ok")]) {
                    if first == nil { first = Int((CFAbsoluteTimeGetCurrent() - start) * 1000) }
                    text += chunk
                }
                vm.testResult = "Works. First token in \(first ?? 0) ms"
            } catch {
                vm.testResult = error.localizedDescription
            }
            vm.testing = false
        }
    }

    private func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct Perms {
    var screen: Bool
    var mic: Bool
    var speech: Bool
    var accessibility: Bool

    static func read() -> Perms {
        Perms(screen: CGPreflightScreenCaptureAccess(),
              mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              speech: SFSpeechRecognizer.authorizationStatus() == .authorized,
              accessibility: AXIsProcessTrusted())
    }
}

private struct PermRow: View {
    let title: String
    let granted: Bool
    let grant: () -> Void

    var body: some View {
        LabeledContent(title) {
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
                    .font(.callout)
            } else {
                Button("Allow…", action: grant)
            }
        }
    }
}

@MainActor
final class SettingsVM: ObservableObject {
    @Published var keyDraft = ""
    @Published var testResult: String?
    @Published var testing = false
    @Published var perms = Perms.read()
}
