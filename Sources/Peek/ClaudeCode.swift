import Foundation

/// Runs answers through the local `claude` CLI, so they're billed to the
/// user's Claude Pro or Max plan: no API key.
///
/// Starting the CLI takes about a second, so one process is always started
/// ahead of time and left waiting on stdin. A question is written to it
/// the moment it's asked, and a fresh one is started right after for the
/// next question.
final class ClaudeCode {
    static let shared = ClaudeCode()

    private let lock = NSLock()
    private var ready: (process: Process, model: String, path: String)?

    /// The system prompt is fixed at launch, so everything that changes per
    /// question (screenshot size, history) travels in the message instead.
    static let systemPrompt = """
    You are Peek, a fast, friendly assistant that lives next to the user's cursor on macOS. \
    Answer in 1 to 3 short sentences unless the user asks for more. Replies are often read aloud, \
    so prefer plain sentences over lists, tables or code unless they are asked for.
    When a screenshot is attached, use it to answer. When showing the user where something is \
    would help (a button, a menu, a field), start your reply with exactly one tag [POINT:x,y:label], \
    where x,y are pixel coordinates of that element's center in the screenshot and label names it \
    in 1 to 3 words. Example: [POINT:412,88:Share button] Click Share, then choose Copy Link. \
    Always follow the tag with your answer. Never mention the tag or coordinates.
    """

    static func detectPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude", "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude", "\(home)/.bun/bin/claude",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Makes sure a process for this model is started and waiting.
    func prewarm(model: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        if let r = ready, r.process.isRunning, r.model == model, r.path == path { return }
        ready?.process.terminate()
        ready = (try? spawn(model: model, path: path)).map { ($0, model, path) }
    }

    func shutdown() {
        lock.lock(); defer { lock.unlock() }
        ready?.process.terminate()
        ready = nil
    }

    private func take(model: String, path: String) throws -> Process {
        lock.lock(); defer { lock.unlock() }
        let p: Process
        if let r = ready, r.process.isRunning, r.model == model, r.path == path {
            p = r.process
        } else {
            ready?.process.terminate()
            p = try spawn(model: model, path: path)
        }
        // Start the next one now so the following question is warm too.
        ready = (try? spawn(model: model, path: path)).map { ($0, model, path) }
        return p
    }

    private static let workDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Peek/claude", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private func spawn(model: String, path: String) throws -> Process {
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw LLMError.api("Couldn't find the claude CLI at \(path). Install Claude Code, or set its path in Settings.")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--verbose", "--include-partial-messages",
            "--model", model,
            "--system-prompt", Self.systemPrompt,
            // A bare session: no tools, MCP servers, hooks, settings or saved
            // history. Each of these adds startup time or prompt tokens.
            "--tools", "", "--strict-mcp-config", "--setting-sources", "",
            "--disable-slash-commands", "--no-session-persistence",
        ]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
        env["CLAUDE_CODE_ENTRYPOINT"] = "sdk-cli"
        p.environment = env
        p.currentDirectoryURL = Self.workDir
        p.standardInput = Pipe()
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try p.run()
        return p
    }

    func stream(_ cfg: RequestConfig, shot: Shot?, messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { cont in
            let process: Process
            do { process = try take(model: cfg.model, path: cfg.cliPath ?? "") } catch {
                cont.finish(throwing: error); return
            }
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let input = process.standardInput as! Pipe
                    let output = (process.standardOutput as! Pipe).fileHandleForReading
                    let errors = (process.standardError as! Pipe).fileHandleForReading

                    try input.fileHandleForWriting.write(contentsOf: Self.encode(shot: shot, messages: messages))
                    try input.fileHandleForWriting.close() // one question per process

                    var finished = false
                    for try await line in output.bytes.lines {
                        try Task.checkCancellation()
                        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                        switch obj["type"] as? String {
                        case "stream_event":
                            if let e = obj["event"] as? [String: Any], e["type"] as? String == "content_block_delta",
                               let d = e["delta"] as? [String: Any], let t = d["text"] as? String, !t.isEmpty {
                                cont.yield(t)
                            }
                        case "result":
                            if obj["is_error"] as? Bool == true || (obj["subtype"] as? String).map({ $0 != "success" }) == true {
                                throw LLMError.api(Self.friendly(obj["result"] as? String ?? "Claude Code returned an error."))
                            }
                            finished = true
                        default: break
                        }
                        if finished { break }
                    }
                    if !finished {
                        let err = String(data: errors.availableData, encoding: .utf8) ?? ""
                        throw LLMError.api(Self.friendly(err.isEmpty ? "Claude Code exited without an answer." : err))
                    }
                    cont.finish()
                } catch {
                    if process.isRunning { process.terminate() }
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in
                task.cancel()
                if process.isRunning { process.terminate() }
            }
        }
    }

    /// One user message: earlier turns as text, then the screenshot and question.
    private static func encode(shot: Shot?, messages: [ChatMessage]) throws -> Data {
        var text = ""
        let earlier = messages.dropLast()
        if !earlier.isEmpty {
            text += "Earlier in this conversation:\n"
            for m in earlier { text += (m.role == "user" ? "User: " : "You: ") + m.text + "\n" }
            text += "\n"
        }
        if let shot { text += "(Screenshot attached, \(shot.width)x\(shot.height) pixels.)\n" }
        text += messages.last?.text ?? ""

        var content: [[String: Any]] = []
        if let shot {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                        "data": shot.jpeg.base64EncodedString()]])
        }
        content.append(["type": "text", "text": text])
        let msg: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        var data = try JSONSerialization.data(withJSONObject: msg)
        data.append(0x0A)
        return data
    }

    private static func friendly(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.localizedCaseInsensitiveContains("login") || t.localizedCaseInsensitiveContains("logged in") {
            return "Claude Code isn't signed in. Run `claude` in Terminal once and sign in with your Pro or Max account."
        }
        return String(t.prefix(400))
    }
}
