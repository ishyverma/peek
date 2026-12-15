import Foundation

struct ChatMessage: Sendable {
    let role: String   // "user" or "assistant"
    let text: String
    var imageJPEG: Data? = nil
}

enum LLMError: LocalizedError {
    case badURL
    case http(Int, String)
    case api(String)

    var errorDescription: String? {
        switch self {
        case .badURL: "The base URL is not valid."
        case let .http(code, msg): "HTTP \(code): \(msg)"
        case let .api(msg): msg
        }
    }
}

enum LLMClient {
    /// One shared session: TLS and HTTP/2 connections are reused across
    /// questions, which is most of the latency win after the first ask.
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 60
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpShouldUsePipelining = true
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    private static var lastWarm: [String: Date] = [:]
    private static let warmLock = NSLock()

    /// Opens DNS + TCP + TLS to the provider while the user is still
    /// holding the key or typing, so the real request skips the handshake.
    static func warm(_ base: URL) {
        guard let host = base.host else { return }
        warmLock.lock()
        let recent = lastWarm[host].map { Date().timeIntervalSince($0) < 20 } ?? false
        if !recent { lastWarm[host] = Date() }
        warmLock.unlock()
        guard !recent else { return }
        var r = URLRequest(url: base)
        r.httpMethod = "HEAD"
        r.timeoutInterval = 5
        session.dataTask(with: r).resume()
    }

    static func stream(_ cfg: RequestConfig, system: String, messages: [ChatMessage], shot: Shot? = nil) -> AsyncThrowingStream<String, Error> {
        if cfg.provider == .claudeCode {
            return ClaudeCode.shared.stream(cfg, system: system, shot: shot, messages: messages)
        }
        return AsyncThrowingStream { cont in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let req = try makeRequest(cfg, system: system, messages: messages)
                    let (bytes, resp) = try await session.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if status != 200 {
                        var body = ""
                        for try await line in bytes.lines {
                            body += line
                            if body.count > 4000 { break }
                        }
                        throw LLMError.http(status, errorMessage(body))
                    }
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }
                        if let err = obj["error"] {
                            throw LLMError.api(errorMessage(err))
                        }
                        if let t = deltaText(obj, anthropic: cfg.provider.isAnthropic), !t.isEmpty {
                            cont.yield(t)
                        }
                        if cfg.provider.isAnthropic, obj["type"] as? String == "message_stop" { break }
                    }
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Request building

    private static func makeRequest(_ cfg: RequestConfig, system: String, messages: [ChatMessage]) throws -> URLRequest {
        let path = cfg.provider.isAnthropic ? "messages" : "chat/completions"
        let url = cfg.base.appendingPathComponent(path)
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let body: [String: Any]
        if cfg.provider.isAnthropic {
            r.setValue(cfg.key, forHTTPHeaderField: "x-api-key")
            r.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": cfg.model,
                "max_tokens": 1024,
                "stream": true,
                "system": system,
                "messages": messages.map(anthropicMessage),
            ]
        } else {
            if !cfg.key.isEmpty { r.setValue("Bearer \(cfg.key)", forHTTPHeaderField: "Authorization") }
            if cfg.provider == .openrouter {
                r.setValue("https://github.com/peek-app/peek", forHTTPHeaderField: "HTTP-Referer")
                r.setValue("Peek", forHTTPHeaderField: "X-Title")
            }
            var b: [String: Any] = [
                "model": cfg.model,
                "stream": true,
                "max_tokens": 1024,
                "temperature": 0.4,
                "messages": [["role": "system", "content": system]] + messages.map(openAIMessage),
            ]
            if cfg.provider == .ollama { b["keep_alive"] = "30m" } // keep weights hot in RAM
            // Thinking models can spend many seconds reasoning before the first
            // visible token. For a quick screen helper, skip it where supported.
            if cfg.provider == .ollama || cfg.provider == .gemini { b["reasoning_effort"] = "none" }
            body = b
        }
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        return r
    }

    private static func openAIMessage(_ m: ChatMessage) -> [String: Any] {
        guard let img = m.imageJPEG else { return ["role": m.role, "content": m.text] }
        return ["role": m.role, "content": [
            ["type": "text", "text": m.text],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(img.base64EncodedString())"]],
        ]]
    }

    private static func anthropicMessage(_ m: ChatMessage) -> [String: Any] {
        guard let img = m.imageJPEG else { return ["role": m.role, "content": m.text] }
        return ["role": m.role, "content": [
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": img.base64EncodedString()]],
            ["type": "text", "text": m.text],
        ]]
    }

    // MARK: - Response parsing

    private static func deltaText(_ obj: [String: Any], anthropic: Bool) -> String? {
        if anthropic {
            guard obj["type"] as? String == "content_block_delta",
                  let delta = obj["delta"] as? [String: Any] else { return nil }
            return delta["text"] as? String
        }
        guard let choices = obj["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else { return nil }
        return delta["content"] as? String
    }

    private static func errorMessage(_ any: Any) -> String {
        if let s = any as? String {
            if let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) {
                if let arr = obj as? [Any], let first = arr.first { return errorMessage(first) }
                return errorMessage(obj)
            }
            return s.isEmpty ? "No response body" : String(s.prefix(300))
        }
        if let d = any as? [String: Any] {
            if let e = d["error"] { return errorMessage(e) }
            if let m = d["message"] as? String { return m }
        }
        return String(describing: any).prefix(300).description
    }
}
