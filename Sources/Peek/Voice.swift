import AVFoundation
import CoreAudio
import Speech

/// Speech to text with Apple's SpeechAnalyzer (macOS 26+): the newer
/// on-device model behind live transcription, much better at names and
/// accents than the older recognizer, and built for continuous listening.
///
/// Two ways to use it:
/// - push to talk: `start()` while fn is held, `stop()` returns the text;
/// - always listening: `startContinuous()` and `onUtterance` fires each time
///   you finish a sentence (about 0.8 s of quiet after speech).
@MainActor
final class Listener: ObservableObject {
    @Published var transcript = ""
    @Published var level: Float = 0
    @Published private(set) var continuous = false
    @Published var status = ""

    /// Called with each finished sentence in always-listening mode.
    var onUtterance: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var finalized = ""
    private var volatile = ""
    private var lastVoice = Date.distantPast
    private var lastResult = Date.distantPast
    private var silenceTimer: Timer?
    private var running = false
    /// When the microphone last delivered audio, and when listening last started.
    private var lastBuffer = Date.distantPast
    private var startedAt = Date.distantPast
    private var recovering = false
    private var routeObserver: NSObjectProtocol?
    private var cutting = false

    static func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        return speech && mic
    }

    // MARK: Push to talk

    func start() throws {
        guard !running else { transcript = ""; finalized = ""; volatile = ""; return }
        transcript = ""
        Task { await self.begin() }
    }

    /// Stops the mic and returns everything said, finalized.
    func stop() async -> String {
        guard running, !continuous else { return transcript.trimmingCharacters(in: .whitespacesAndNewlines) }
        await end()
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Always listening

    func startContinuous() {
        guard !continuous else { return }
        continuous = true
        // Plugging in headphones, AirPods connecting or a call starting
        // stops the audio engine without a word: start again on the new device.
        if routeObserver == nil {
            routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recover("audio device changed") }
            }
        }
        Task { await self.begin() }
        silenceTimer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSilence() }
        }
        RunLoop.main.add(t, forMode: .common)
        silenceTimer = t
    }

    func stopContinuous() {
        guard continuous else { return }
        continuous = false
        silenceTimer?.invalidate()
        silenceTimer = nil
        Task { await self.end() }
    }

    /// Clears what was heard so far, e.g. after Peek takes a command.
    func resetUtterance() {
        finalized = ""
        volatile = ""
        transcript = ""
    }

    /// Stops and starts listening again, keeping always-listening alive.
    private func recover(_ why: String) {
        guard continuous, !recovering else { return }
        recovering = true
        Log.write("restarting the microphone: \(why)")
        Task {
            await end()
            try? await Task.sleep(nanoseconds: 300_000_000)
            if continuous { await begin() }
            recovering = false
        }
    }

    private func checkSilence() {
        guard continuous, !cutting else { return }
        // Watchdog: listening, but the microphone has gone quiet for good (no
        // audio at all, not just silence), or starting failed: try again.
        let now = Date()
        if !recovering, now.timeIntervalSince(startedAt) > 4 {
            if running, now.timeIntervalSince(lastBuffer) > 3 { recover("no audio for 3 s"); return }
            if !running { startedAt = now; recover("not running") ; return }
        }
        let text = (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let quiet = Date().timeIntervalSince(lastVoice)
        let settled = Date().timeIntervalSince(lastResult)
        // 1.2 s of quiet ends a sentence: long enough for a natural pause
        // mid-command ("open... Instagram"), short enough to feel quick.
        guard quiet > 1.2, settled > 0.35 else { return }
        cut()
    }

    /// Ends the sentence now (fn released) instead of waiting for a pause.
    func endUtteranceNow() {
        guard continuous, !cutting else { return }
        // A beat for the last word to reach the recognizer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.cutting else { return }
            self.cut()
        }
    }

    private func cut() {
        cutting = true
        Task {
            // Ask the model to finalize what it has, so the last words aren't lost.
            try? await analyzer?.finalize(through: nil)
            try? await Task.sleep(nanoseconds: 120_000_000)
            let sentence = (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
            resetUtterance()
            cutting = false
            if !sentence.isEmpty {
                Log.write("utterance: \"\(sentence)\"")
                onUtterance?(sentence)
            }
        }
    }

    // MARK: Session

    private func begin() async {
        guard !running else { return }
        running = true
        startedAt = Date()
        lastBuffer = Date()
        finalized = ""
        volatile = ""
        do {
            try await startAnalyzer()
        } catch {
            Log.write("speech engine failed: \(error)")
            status = "Speech recognition isn't available: \(error.localizedDescription)"
            running = false
        }
    }

    private func end() async {
        guard running else { return }
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        input?.finish()
        input = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        // Let the last final results land (normally well under 300 ms).
        let deadline = Date().addingTimeInterval(0.6)
        while let t = resultsTask, !t.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 30_000_000)
            if resultsDone { break }
        }
        resultsTask?.cancel()
        resultsTask = nil
        analyzer = nil
        running = false
        level = 0
    }

    private var resultsDone = false

    /// Locale, model download and audio format are resolved once and cached,
    /// so pressing fn starts capturing immediately.
    private static var cached: (id: String, locale: Locale, format: AVAudioFormat)?

    /// The language setting, with "Automatic" worked out.
    static var wantedLanguage: String {
        let id = UserDefaults.standard.string(forKey: "speechLanguage") ?? ""
        return id.isEmpty ? SpeechLanguage.automatic() : id
    }

    func warmUp() async {
        _ = try? await Self.resolve(status: { self.status = $0 })
    }

    /// Restarts listening after the language changes.
    func restart() async {
        let wasContinuous = continuous
        if wasContinuous { stopContinuous() }
        while running { try? await Task.sleep(nanoseconds: 50_000_000) }
        Self.cached = nil
        await warmUp()
        if wasContinuous { startContinuous() }
    }

    private static func resolve(status: @escaping @MainActor (String) -> Void) async throws -> (Locale, AVAudioFormat) {
        let wanted = wantedLanguage
        if let c = cached, c.id == wanted { return (c.locale, c.format) }
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: wanted))
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) }
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        let resolved = locale ?? Locale(identifier: "en-US")
        let r = try await finishResolve(resolved, status: status)
        cached = (wanted, r.0, r.1)
        return r
    }

    private static func finishResolve(_ locale: Locale, status: @escaping @MainActor (String) -> Void) async throws -> (Locale, AVAudioFormat) {
        let probe = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            await status("Downloading the speech model (one time)…")
            Log.write("downloading speech assets for \(locale.identifier)")
            try await req.downloadAndInstall()
            await status("")
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) else {
            throw LLMError.api("No audio format for speech recognition")
        }
        Log.write("speech model ready: \(locale.identifier), \(Int(format.sampleRate)) Hz")
        return (locale, format)
    }

    private func startAnalyzer() async throws {
        let (locale, format) = try await Self.resolve(status: { self.status = $0 })

        // 1. Mic first. Audio queues in the stream until the analyzer reads it,
        //    so nothing said right after pressing fn is lost.
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        let node = engine.inputNode
        let micFormat = node.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: micFormat, to: format) else {
            throw LLMError.api("Can't convert microphone audio")
        }
        var lastLevel = Date.distantPast
        node.installTap(onBus: 0, bufferSize: 2048, format: micFormat) { [weak self] buffer, _ in
            var rms: Float = 0
            if let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                rms = sqrt(sum / Float(max(n, 1)))
            }
            let now = Date()
            let lvl = min(1, rms * 12)
            let voiced = rms > 0.012
            if now.timeIntervalSince(lastLevel) > 0.033 || voiced {
                lastLevel = now
                Task { @MainActor in
                    self?.lastBuffer = now
                    self?.level = lvl
                    if voiced { self?.lastVoice = now }
                }
            }
            let ratio = format.sampleRate / micFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var fed = false
            var err: NSError?
            converter.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if err == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
        }
        engine.prepare()
        try engine.start()

        // 2. Then the analyzer.
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let context = AnalysisContext()
        context.contextualStrings[.general] = Self.hints
        try? await analyzer.setContext(context)
        self.analyzer = analyzer

        resultsDone = false
        resultsTask = Task { [weak self] in
            do {
                for try await r in transcriber.results {
                    let text = String(r.text.characters)
                    await MainActor.run {
                        guard let self else { return }
                        self.lastResult = Date()
                        if r.isFinal { self.finalized += text; self.volatile = "" } else { self.volatile = text }
                        self.transcript = (self.finalized + self.volatile).trimmingCharacters(in: .whitespaces)
                    }
                }
            } catch {}
            await MainActor.run { self?.resultsDone = true }
        }
        try await analyzer.start(inputSequence: stream)
        Log.write("speech engine started (\(locale.identifier), continuous=\(continuous))")
    }

    // MARK: Vocabulary

    /// Adds what's on screen right now (account names, buttons, titles) to the
    /// words the recognizer listens for, so you can say them and be understood.
    func updateContext(_ screenWords: [String]) {
        guard let analyzer else { return }
        let words = Array((Self.hints + screenWords.prefix(80)).prefix(300))
        Task {
            let context = AnalysisContext()
            context.contextualStrings[.general] = words
            try? await analyzer.setContext(context)
        }
    }

    /// Your own words and most visited sites first, then app names.
    static var hints: [String] {
        Array((SpeechFix.recognizerHints.prefix(120) + vocabulary).prefix(220))
    }

    /// Apps and sites people name in commands, so they're heard correctly.
    static let vocabulary: [String] = {
        var words = ["Peek", NSFullUserName(), "Brave", "Brave Browser", "Safari", "Chrome", "Arc", "Firefox", "YouTube", "Instagram",
                     "WhatsApp", "Gmail", "Twitter", "LinkedIn", "Spotify", "Notion", "Slack", "Discord",
                     "Excalidraw", "Figma", "Ghostty", "iTerm", "Terminal", "VS Code", "Cursor", "Zed",
                     "ChatGPT", "Claude", "GitHub", "Finder", "Notes", "Calendar", "Messages", "Reddit"]
        for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".app") {
                words.append(String(name.dropLast(4)))
            }
        }
        return Array(Set(words)).sorted().prefix(150).map { $0 }
    }()
}

/// Whether any app is playing sound right now (a video, music, a call).
/// Always-listening mode then waits for "Peek" so it doesn't act on what
/// the video says.
enum AudioOutput {
    static var isPlaying: Bool {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }
}
