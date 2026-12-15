import Foundation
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
    /// Path to the claude CLI. Empty means auto-detect.
    @Published var cliPath: String { didSet { d.set(cliPath, forKey: "cliPath") } }

    var resolvedCLIPath: String { cliPath.isEmpty ? (ClaudeCode.detectPath() ?? "") : cliPath }

    /// Keys are cached after the first Keychain read so a request never waits on it.
    private var keyCache: [ProviderID: String] = [:]

    private init() {
        // With Claude Code installed, default to it: no key needed.
        provider = ProviderID(rawValue: d.string(forKey: "provider") ?? "") ?? (ClaudeCode.detectPath() != nil ? .claudeCode : .groq)
        cliPath = d.string(forKey: "cliPath") ?? ""
        agentMode = AgentMode(rawValue: d.string(forKey: "agentMode") ?? "") ?? .always
        fnToTalk = d.object(forKey: "fnToTalk") as? Bool ?? true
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
