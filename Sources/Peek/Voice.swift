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
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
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

/// Speaks the reply sentence by sentence while it is still streaming, so
/// the voice starts after the first sentence instead of the last token.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var spoken = 0
    private lazy var voice: AVSpeechSynthesisVoice? = {
        let lang = AVSpeechSynthesisVoice.currentLanguageCode()
        let prefix = String(lang.prefix(2))
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(prefix) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: lang)
    }()

    func reset() {
        spoken = 0
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }

    func feed(_ text: String) {
        let chars = Array(text)
        guard chars.count > spoken + 1 else { return }
        var cut = -1
        var i = spoken
        while i < chars.count - 1 {
            if ".!?\n".contains(chars[i]), chars[i + 1].isWhitespace { cut = i + 1 }
            i += 1
        }
        guard cut > spoken else { return }
        say(String(chars[spoken..<cut]))
        spoken = cut
    }

    func finish(_ text: String) {
        let chars = Array(text)
        if chars.count > spoken { say(String(chars[spoken...])) }
        spoken = chars.count
    }

    private func say(_ raw: String) {
        let clean = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let u = AVSpeechUtterance(string: clean)
        u.voice = voice
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.06
        u.preUtteranceDelay = 0
        synth.speak(u)
    }
}
