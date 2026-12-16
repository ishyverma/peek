import Foundation
import ServiceManagement
import Carbon.HIToolbox

enum HotkeyPreset: String, CaseIterable, Identifiable {
    case controlOptionSpace, optionSpace, controlSpace, commandShiftSpace, optionBacktick

    var id: String { rawValue }

    var label: String {
        switch self {
        case .controlOptionSpace: "⌃⌥ Space"
        case .optionSpace: "⌥ Space"
        case .controlSpace: "⌃ Space"
        case .commandShiftSpace: "⇧⌘ Space"
        case .optionBacktick: "⌥ `"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .optionBacktick: UInt32(kVK_ANSI_Grave)
        default: UInt32(kVK_Space)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .controlOptionSpace: UInt32(controlKey | optionKey)
        case .optionSpace, .optionBacktick: UInt32(optionKey)
        case .controlSpace: UInt32(controlKey)
        case .commandShiftSpace: UInt32(cmdKey | shiftKey)
        }
    }
}

enum VoiceMode: String, CaseIterable, Identifiable {
    case always, holdFn
    var id: String { rawValue }
    var label: String {
        switch self {
        case .always: "Always listening"
        case .holdFn: "Only while I hold fn"
        }
    }
}

/// Languages offered in Settings. Every one runs on this Mac.
enum SpeechLanguage {
    static let options: [(id: String, label: String)] = [
        ("", "Automatic"),
        ("mul_IN", "Hinglish: English + Indian languages"),
        ("hi_IN", "Hindi"),
        ("en_IN", "English (India)"),
        ("en_US", "English (US)"),
        ("en_GB", "English (UK)"),
        ("bn_IN", "Bengali"), ("gu_IN", "Gujarati"), ("kn_IN", "Kannada"), ("ml_IN", "Malayalam"),
        ("mr_IN", "Marathi"), ("pa_IN", "Punjabi"), ("ta_IN", "Tamil"), ("te_IN", "Telugu"), ("ur_IN", "Urdu"),
        ("es_ES", "Spanish"), ("fr_FR", "French"), ("de_DE", "German"), ("it_IT", "Italian"),
        ("pt_BR", "Portuguese"), ("ja_JP", "Japanese"), ("ko_KR", "Korean"), ("zh_CN", "Chinese"),
    ]

    /// Automatic: someone in India, or with an Indian language in their list,
    /// gets the mixed model that understands Hindi, English and both at once.
    static func automatic() -> String {
        let indic = ["hi", "bn", "gu", "kn", "ml", "mr", "pa", "ta", "te", "ur", "or", "ne"]
        let prefs = Locale.preferredLanguages.map { $0.lowercased() }
        if Locale.current.region?.identifier == "IN" || prefs.contains(where: { p in indic.contains { p.hasPrefix($0) } || p.hasSuffix("-in") }) {
            return "mul_IN"
        }
        return Locale.current.identifier
    }
}

enum AgentMode: String, CaseIterable, Identifiable {
    case off, ask, always
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Never, only answer and point"
        case .ask: "Ask me first"
        case .always: "Always allowed"
        }
    }
}

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    @Published var provider: ProviderID { didSet { d.set(provider.rawValue, forKey: "provider") } }
    @Published var models: [String: String] { didSet { d.set(models, forKey: "models") } }
    @Published var bases: [String: String] { didSet { d.set(bases, forKey: "bases") } }
    @Published var sendScreen: Bool { didSet { d.set(sendScreen, forKey: "sendScreen") } }
    @Published var customVision: Bool { didSet { d.set(customVision, forKey: "customVision") } }
    @Published var hotkey: HotkeyPreset { didSet { d.set(hotkey.rawValue, forKey: "hotkey") } }
    @Published var agentMode: AgentMode { didSet { d.set(agentMode.rawValue, forKey: "agentMode") } }
    @Published var fnToTalk: Bool { didSet { d.set(fnToTalk, forKey: "fnToTalk") } }
    @Published var voiceMode: VoiceMode { didSet { d.set(voiceMode.rawValue, forKey: "voiceMode") } }
    /// Always require "Peek, ..." before a command (otherwise only while audio plays).
    @Published var requireWakeWord: Bool { didSet { d.set(requireWakeWord, forKey: "requireWakeWord") } }
    /// Speech recognition language, e.g. "mul_IN". Empty means pick from the Mac's language and region.
    @Published var speechLanguage: String { didSet { d.set(speechLanguage, forKey: "speechLanguage") } }
    /// Names Peek should hear right: sites, people, projects. Comma or line separated.
    @Published var customWords: String { didSet { d.set(customWords, forKey: "customWords") } }
    /// Learn the sites you visit most from your browser history, so they're heard right.
    @Published var learnSites: Bool { didSet { d.set(learnSites, forKey: "learnSites"); SpeechFix.reload() } }
    /// Show Peek beside the cursor: it listens, shows what it heard and what it's doing.
    @Published var showBuddy: Bool { didSet { d.set(showBuddy, forKey: "showBuddy") } }
    /// Start Peek when you log in, so it's always there and listening.
    @Published var openAtLogin: Bool { didSet { d.set(openAtLogin, forKey: "openAtLogin"); LoginItem.apply(openAtLogin) } }
    /// Path to the claude CLI. Empty means auto-detect.
    @Published var cliPath: String { didSet { d.set(cliPath, forKey: "cliPath") } }

    var resolvedCLIPath: String { cliPath.isEmpty ? (ClaudeCode.detectPath() ?? "") : cliPath }

    /// Keys are cached after the first Keychain read so a request never waits on it.
    private var keyCache: [ProviderID: String] = [:]

    private init() {
        // With Claude Code installed, default to it: no key needed.
        provider = ProviderID(rawValue: d.string(forKey: "provider") ?? "") ?? (ClaudeCode.detectPath() != nil ? .claudeCode : .groq)
        cliPath = d.string(forKey: "cliPath") ?? ""
        speechLanguage = d.string(forKey: "speechLanguage") ?? ""
        customWords = d.string(forKey: "customWords") ?? ""
        learnSites = d.object(forKey: "learnSites") as? Bool ?? true
        showBuddy = d.object(forKey: "showBuddy") as? Bool ?? true
        openAtLogin = d.object(forKey: "openAtLogin") as? Bool ?? true
        agentMode = AgentMode(rawValue: d.string(forKey: "agentMode") ?? "") ?? .always
        fnToTalk = d.object(forKey: "fnToTalk") as? Bool ?? true
        voiceMode = VoiceMode(rawValue: d.string(forKey: "voiceMode") ?? "") ?? .always
        requireWakeWord = d.object(forKey: "requireWakeWord") as? Bool ?? false
        models = d.dictionary(forKey: "models") as? [String: String] ?? [:]
        bases = d.dictionary(forKey: "bases") as? [String: String] ?? [:]
        sendScreen = d.object(forKey: "sendScreen") as? Bool ?? true
        customVision = d.object(forKey: "customVision") as? Bool ?? true
        // ⌥Space is often taken by Spotlight or ChatGPT, so default to ⌃⌥Space.
        hotkey = HotkeyPreset(rawValue: d.string(forKey: "hotkey") ?? "") ?? .controlOptionSpace
    }

    var model: String {
        get { models[provider.rawValue].flatMap { $0.isEmpty ? nil : $0 } ?? provider.defaultModel }
        set { models[provider.rawValue] = newValue }
    }

    var baseURL: String {
        get { bases[provider.rawValue].flatMap { $0.isEmpty ? nil : $0 } ?? provider.baseURL }
        set { bases[provider.rawValue] = newValue }
    }

    func key(for p: ProviderID) -> String {
        if let k = keyCache[p] { return k }
        let k = Keychain.get(p.rawValue) ?? ""
        keyCache[p] = k
        return k
    }

    func setKey(_ value: String, for p: ProviderID) {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        keyCache[p] = v
        Keychain.set(v, for: p.rawValue)
        objectWillChange.send()
    }

    var isReady: Bool {
        if provider == .claudeCode { return !resolvedCLIPath.isEmpty }
        return !provider.needsKey || !key(for: provider).isEmpty
    }

    /// Starts whatever makes the next answer fast for the current provider.
    func warm() {
        guard let cfg = snapshot() else { return }
        if cfg.provider == .claudeCode {
            ClaudeCode.shared.prewarm(model: cfg.model, path: cfg.cliPath ?? "",
                                      system: ReplyParser.systemPrompt(agent: agentMode != .off))
        }
        else { LLMClient.warm(cfg.base) }
    }

    var visionEnabled: Bool {
        sendScreen && (provider == .custom ? customVision : provider.vision)
    }

    func snapshot() -> RequestConfig? { snapshot(for: provider, screen: sendScreen) }

    /// Builds a config for any provider without changing saved settings.
    func snapshot(for p: ProviderID, screen: Bool, model override: String? = nil) -> RequestConfig? {
        if p == .claudeCode {
            let m = override ?? models[p.rawValue].flatMap { $0.isEmpty ? nil : $0 } ?? p.defaultModel
            return RequestConfig(provider: p, model: m, key: "", base: URL(fileURLWithPath: resolvedCLIPath),
                                 vision: screen, cliPath: resolvedCLIPath)
        }
        var s = (bases[p.rawValue].flatMap { $0.isEmpty ? nil : $0 } ?? p.baseURL).trimmingCharacters(in: .whitespaces)
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s) else { return nil }
        let m = override ?? models[p.rawValue].flatMap { $0.isEmpty ? nil : $0 } ?? p.defaultModel
        let vision = screen && (p == .custom ? customVision : p.vision)
        return RequestConfig(provider: p, model: m, key: key(for: p), base: url, vision: vision)
    }
}

/// Registers Peek as a login item (System Settings › General › Login Items).
enum LoginItem {
    static func apply(_ on: Bool) {
        let app = SMAppService.mainApp
        do {
            if on, app.status != .enabled { try app.register() }
            if !on, app.status == .enabled { try app.unregister() }
        } catch {
            Log.write("login item \(on ? "register" : "unregister") failed: \(error.localizedDescription)")
        }
        Log.write("login item: \(app.status.rawValue)")
    }
}
