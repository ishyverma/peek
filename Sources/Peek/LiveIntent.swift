import Foundation

/// Acting while you're still talking. The live transcript is split into
/// clauses ("open WhatsApp" / "aur mom ko message karo"); a clause that
/// plainly opens an installed app or a known site is carried out the moment
/// it's complete, without waiting for the model or the end of the sentence.
/// The model then gets only the rest, told what's already done.
enum LiveIntent {
    enum Target: Equatable {
        case app(String)
        case url(String)

        var done: String {
            switch self {
            case let .app(a): "Opened \(a)"
            case let .url(u): "Opened \(URL(string: u)?.host?.replacingOccurrences(of: "www.", with: "") ?? u)"
            }
        }
    }

    /// Splits on "and", "then", "aur", "phir", commas and full stops.
    static func clauses(_ text: String) -> [String] {
        let marked = text.replacingOccurrences(
            of: #"(?i)\s*(?:[,;!?]|\.(?=\s|$)|\band then\b|\bthen\b|\band\b|\baur\b|\bphir\b|\bfir\b|\bfhir\b|और|फिर)\s*"#,
            with: "\u{1}", options: .regularExpression)
        return marked.split(separator: "\u{1}").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static let openBefore = try! NSRegularExpression(
        pattern: #"^(?:please\s+|can you\s+|bhai\s+|zara\s+)?(?:open|launch|start|go to|switch to|show me|show|khol|kholo|खोलो)\s+(?:up\s+)?(.+)$"#,
        options: [.caseInsensitive])
    private static let openAfter = try! NSRegularExpression(
        pattern: #"^(.+?)\s+(?:kholo|khol do|khol de|kholna|open karo|open kar do|open kar de|open kro|chalu karo|start karo|खोलो|खोल दो)$"#,
        options: [.caseInsensitive])

    private static let verbs = #"(?:open|launch|go to|switch to|khol|kholo|खोलो)"#
    private static let afterVerbs = #"(?:kholo|khol do|khol de|kholna|open karo|open kar do|open kar de|open kro|chalu karo|start karo|खोलो|खोल दो)"#

    /// What a clause opens, if that's all it does and the name is certain.
    /// `anywhere`: the user is talking to Peek (fn held, "hey Peek"), so
    /// "... jaldi, open Calculator" counts even after other words.
    static func target(of clause: String, anywhere: Bool = false) -> Target? {
        var c = clause.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if let t = parse(c) { return t }
        guard anywhere else { return nil }
        // "jaldi bheji jaldi open calculator" → "open calculator"
        if let r = c.range(of: #"(?i)\b"# + verbs + #"\s+\S.*$"#, options: .regularExpression) {
            if let t = parse(String(c[r])) { return t }
        }
        // "bhai jaldi WhatsApp kholo" → try the last one, two, three words before the verb.
        if let r = c.range(of: #"(?i)\s+"# + afterVerbs + #"$"#, options: .regularExpression) {
            let words = c[..<r.lowerBound].split(separator: " ")
            for n in 1...min(3, words.count) {
                c = words.suffix(n).joined(separator: " ") + " kholo"
                if let t = parse(c) { return t }
            }
        }
        return nil
    }

    private static func parse(_ c: String) -> Target? {
        let ns = c as NSString
        let all = NSRange(location: 0, length: ns.length)
        guard let m = openBefore.firstMatch(in: c, range: all) ?? openAfter.firstMatch(in: c, range: all) else { return nil }
        var name = ns.substring(with: m.range(at: 1)).lowercased()
        // "the WhatsApp app for me please" → "whatsapp"
        for junk in [#"^(the|my|mera|meri|mere)\s+"#, #"\s+(app|application|for me|please|plz|website|site|on my mac|mein|me|pe|par)$"#] {
            while let r = name.range(of: junk, options: .regularExpression) { name.removeSubrange(r) }
        }
        name = name.trimmingCharacters(in: .whitespaces)
        // "open YouTube in Brave" or "open WhatsApp and..." is left to the model.
        guard !name.isEmpty, name.split(separator: " ").count <= 3, !name.contains(" in ") else { return nil }

        if name.contains(".") {
            let fixed = SpeechFix.correct(name)
            return .url("https://" + fixed)
        }
        if let app = Apps.match(name) { return .app(app) }
        if let site = sites[name.replacingOccurrences(of: " ", with: "")] { return .url(site) }
        return nil
    }

    /// Sites people open by name when there's no app for them.
    private static let sites: [String: String] = [
        "youtube": "https://www.youtube.com", "instagram": "https://www.instagram.com", "gmail": "https://mail.google.com",
        "twitter": "https://x.com", "x": "https://x.com", "github": "https://github.com", "linkedin": "https://www.linkedin.com",
        "chatgpt": "https://chatgpt.com", "google": "https://www.google.com", "reddit": "https://www.reddit.com",
        "netflix": "https://www.netflix.com", "amazon": "https://www.amazon.in", "flipkart": "https://www.flipkart.com",
        "googledrive": "https://drive.google.com", "drive": "https://drive.google.com", "googledocs": "https://docs.google.com",
        "googlemaps": "https://maps.google.com", "maps": "https://maps.google.com", "facebook": "https://www.facebook.com",
        "whatsappweb": "https://web.whatsapp.com", "claude": "https://claude.ai", "notion": "https://www.notion.so",
    ]
}

/// Installed apps, for "open X" without asking the model.
enum Apps {
    static let names: [String] = {
        var out: [String] = []
        for dir in ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"] {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where n.hasSuffix(".app") {
                out.append(String(n.dropLast(4)))
            }
        }
        return Array(Set(out))
    }()

    /// Spoken name → installed app: exact, without spaces ("vs code"), or by sound.
    static func match(_ spoken: String) -> String? {
        let s = spoken.lowercased()
        let squashed = s.replacingOccurrences(of: " ", with: "")
        if let a = names.first(where: { $0.lowercased() == s || $0.lowercased().replacingOccurrences(of: " ", with: "") == squashed }) { return a }
        let aliases = ["vs code": "Visual Studio Code", "vscode": "Visual Studio Code", "settings": "System Settings",
                       "system preferences": "System Settings", "app store": "App Store", "terminal": "Terminal",
                       "whats app": "WhatsApp", "chrome": "Google Chrome", "brave": "Brave Browser", "music": "Music"]
        if let a = aliases[s], names.contains(a) { return a }
        // By sound, only for names long enough to be sure ("watsap" → WhatsApp).
        guard squashed.count >= 4 else { return nil }
        let key = SpeechFix.soundKey(squashed)
        let close = names.filter { SpeechFix.soundKey($0.lowercased().replacingOccurrences(of: " ", with: "")) == key }
        return close.count == 1 ? close[0] : nil
    }
}
