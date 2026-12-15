import AVFoundation
import Speech

/// Push-to-talk speech recognition. Runs on-device when the Mac supports
/// it: no audio upload, no extra round trip before the question is sent.
@MainActor
final class Listener: ObservableObject {
    @Published var transcript = ""
    @Published var level: Float = 0

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var gotFinal = false
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    /// Apps and sites people name in commands, so they're heard correctly.
    static let vocabulary: [String] = {
        var words = ["Brave", "Brave Browser", "Safari", "Chrome", "Arc", "Firefox", "YouTube", "Instagram",
                     "WhatsApp", "Gmail", "Twitter", "X", "LinkedIn", "Spotify", "Notion", "Slack", "Discord",
                     "Excalidraw", "Figma", "Ghostty", "iTerm", "Terminal", "VS Code", "Cursor", "Zed",
                     "ChatGPT", "Claude", "GitHub", "Finder", "Notes", "Calendar", "Messages", "Reddit"]
        // Plus every app installed on this Mac.
        for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".app") {
                words.append(String(name.dropLast(4)))
            }
        }
        return Array(Set(words)).prefix(100).map { $0 }
    }()

    static func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        return speech && mic
    }

    func start() throws {
        stopEngine()
        transcript = ""
        gotFinal = false
        guard let recognizer, recognizer.isAvailable else { throw LLMError.api("Speech recognition is not available") }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        // Apple's server recognition is noticeably more accurate for names
        // ("Ghostty", "Excalidraw") than on-device, for a small delay.
        req.requiresOnDeviceRecognition = false
        req.taskHint = .search
        req.contextualStrings = Self.vocabulary
        request = req

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        var lastLevel = Date.distantPast
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            req.append(buffer)
            // Meter at ~30 fps for the orb; skip the rest.
            let now = Date()
            guard now.timeIntervalSince(lastLevel) > 0.033, let ch = buffer.floatChannelData?[0] else { return }
            lastLevel = now
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(max(n, 1)))
            let lvl = min(1, rms * 12)
            Task { @MainActor in self?.level = lvl }
        }
        engine.prepare()
        try engine.start()

        task = recognizer.recognitionTask(with: req) { [weak self] result, _ in
            guard let result else { return }
            let text = result.bestTranscription.formattedString
            let final = result.isFinal
            Task { @MainActor in
                self?.transcript = text
                if final { self?.gotFinal = true }
            }
        }
    }

    /// Ends capture and returns the text. Waits at most ~250 ms for the
    /// final result, then falls back to the latest partial.
    func stop() async -> String {
        request?.endAudio()
        stopEngine()
        for _ in 0..<10 where !gotFinal {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        task?.cancel()
        task = nil
        request = nil
        level = 0
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }
}
