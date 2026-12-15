import Foundation

/// Every provider Peek can talk to. All but Anthropic speak the OpenAI
/// `/chat/completions` streaming format, so one code path covers them.
enum ProviderID: String, CaseIterable, Identifiable, Codable {
    case claudeCode, groq, openrouter, gemini, ollama, openai, anthropic, deepseek, kimi, minimax, custom

    var id: String { rawValue }

    var name: String {
        switch self {
        case .claudeCode: "Claude Code (your Pro/Max plan)"
        case .groq: "Groq"
        case .openrouter: "OpenRouter"
        case .gemini: "Gemini"
        case .ollama: "Ollama (local)"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .deepseek: "DeepSeek"
        case .kimi: "Kimi (Moonshot)"
        case .minimax: "MiniMax"
        case .custom: "Custom (OpenAI-compatible)"
        }
    }

    var shortName: String {
        switch self {
        case .claudeCode: "Claude"
        case .ollama: "Ollama"
        case .kimi: "Kimi"
        case .custom: "Custom"
        default: name
        }
    }

    var baseURL: String {
        switch self {
        case .claudeCode: ""
        case .groq: "https://api.groq.com/openai/v1"
        case .openrouter: "https://openrouter.ai/api/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .ollama: "http://localhost:11434/v1"
        case .openai: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .deepseek: "https://api.deepseek.com/v1"
        case .kimi: "https://api.moonshot.ai/v1"
        case .minimax: "https://api.minimax.io/v1"
        case .custom: "http://localhost:1234/v1"
        }
    }

    /// Defaults picked for latency first. Every one can be changed in Settings.
    var defaultModel: String {
        switch self {
        case .claudeCode: "sonnet" // most accurate clicks; haiku is faster for questions
        case .groq: "meta-llama/llama-4-scout-17b-16e-instruct"
        case .openrouter: "google/gemini-2.5-flash-lite"
        case .gemini: "gemini-2.5-flash-lite"
        case .ollama: "gemma3:4b"
        case .openai: "gpt-4.1-mini"
        case .anthropic: "claude-haiku-5-5"
        case .deepseek: "deepseek-chat"
        case .kimi: "kimi-k2-turbo-preview"
        case .minimax: "MiniMax-M2"
        case .custom: "local-model"
        }
    }

    var needsKey: Bool { self != .ollama && self != .custom && self != .claudeCode }

    /// Whether the default model can read screenshots. Text-only providers
    /// still work, they just answer without seeing the screen.
    var vision: Bool {
        switch self {
        case .deepseek, .kimi, .minimax: false
        default: true
        }
    }

    var isAnthropic: Bool { self == .anthropic }

    var keyURL: URL? {
        let s: String? = switch self {
        case .claudeCode: "https://claude.com/claude-code"
        case .groq: "https://console.groq.com/keys"
        case .openrouter: "https://openrouter.ai/keys"
        case .gemini: "https://aistudio.google.com/apikey"
        case .ollama: "https://ollama.com/download"
        case .openai: "https://platform.openai.com/api-keys"
        case .anthropic: "https://console.anthropic.com/settings/keys"
        case .deepseek: "https://platform.deepseek.com/api_keys"
        case .kimi: "https://platform.moonshot.ai/console/api-keys"
        case .minimax: "https://www.minimax.io/platform"
        case .custom: nil
        }
        return s.flatMap(URL.init(string:))
    }
}

/// An immutable snapshot of everything a request needs, so the network
/// code never touches main-actor state.
struct RequestConfig: Sendable {
    let provider: ProviderID
    let model: String
    let key: String
    let base: URL
    let vision: Bool
    var cliPath: String? = nil
}
