import Foundation
import SQLite3

/// Fixes what speech recognition gets wrong before Peek acts on it.
///
/// Recognizers hear sounds, not names: "perch dot vercel dot app" comes back
/// as "perch.versal.app", and a name it has never seen comes back as the
/// nearest common word. Peek repairs that in three layers:
/// 1. spoken forms become written ones ("dot com" → ".com", "at the rate" → "@");
/// 2. anything that looks like a web address is matched against the sites
///    you actually visit and the words you taught Peek, by sound and spelling;
/// 3. the same list goes to the model as hints, so it can fix what's left.
enum SpeechFix {
    // MARK: Known names

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedSites: [String]?

    /// Words and names the user typed in Settings.
    static var customWords: [String] {
        (UserDefaults.standard.string(forKey: "customWords") ?? "")
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static var learnSites: Bool {
        UserDefaults.standard.object(forKey: "learnSites") as? Bool ?? true
    }

    /// Sites visited most in Chromium browsers (Brave, Chrome, Arc, Edge...),
    /// read once per launch. Safari's history needs Full Disk Access, so it's left out.
    static var sites: [String] {
        guard learnSites else { return [] }
        lock.lock(); defer { lock.unlock() }
        if let s = cachedSites { return s }
        let s = readBrowserSites(limit: 60)
        cachedSites = s
        Log.write("learned \(s.count) sites from browser history")
        return s
    }

    static func reload() {
        lock.lock(); cachedSites = nil; lock.unlock()
    }

    /// Everything a spoken command might name: your words first, then your sites.
    static var knownNames: [String] {
        var seen = Set<String>()
        return (customWords + sites).filter { seen.insert($0.lowercased()).inserted }
    }

    /// Words to bias the recognizer toward: whole names plus their parts
    /// ("perch.vercel.app" also adds "perch" and "vercel").
    static var recognizerHints: [String] {
        var out: [String] = []
        for name in knownNames {
            out.append(name)
            if name.contains(".") {
                out += name.split(separator: ".").dropLast().map(String.init).filter { $0.count > 2 && $0 != "www" }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.lowercased()).inserted }
    }

    // MARK: Correction

    /// Spoken form → written form, then names matched against what you know.
    static func correct(_ text: String) -> String {
        var t = normalizeSpoken(text)
        t = fixDomains(t)
        return t
    }

    private static let tlds = "com|app|in|io|ai|dev|org|net|co|me|so|xyz|gg|tv|sh|edu|gov|ly|to|fm|page|site|tech|cloud|live|store|online|info|us|uk"

    /// "perch dot vercel dot app" → "perch.vercel.app", "x dot com" → "x.com",
    /// "डॉट" too. Only chains ending in a real top-level domain are joined, so
    /// "draw a dot in the middle" is left alone.
    static func normalizeSpoken(_ text: String) -> String {
        var t = text
        // Devanagari "dot" and friends, as Hindi recognizers sometimes write them.
        for (from, to) in [("डॉट", " dot "), ("डोट", " dot "), ("कॉम", "com"), ("ऐप", "app")] {
            t = t.replacingOccurrences(of: from, with: to)
        }
        let chain = try! NSRegularExpression(
            pattern: #"\b([a-z0-9][a-z0-9-]*(?:\s*(?:dot|\.)\s*[a-z0-9][a-z0-9-]*)*\s*(?:dot|\.)\s*(?:"# + tlds + #"))\b"#,
            options: [.caseInsensitive])
        let ns = t as NSString
        var result = t
        for m in chain.matches(in: t, range: NSRange(location: 0, length: ns.length)).reversed() {
            let piece = ns.substring(with: m.range)
            let first = piece.lowercased().split(whereSeparator: { $0 == " " || $0 == "." }).first.map(String.init) ?? ""
            if notANameStart.contains(first) { continue } // "a dot in the middle"
            let joined = piece.replacingOccurrences(of: #"\s*(?:\bdot\b|\.)\s*"#, with: ".",
                                                    options: [.regularExpression, .caseInsensitive]).lowercased()
            result = (result as NSString).replacingCharacters(in: m.range, with: joined)
        }
        result = result.replacingOccurrences(of: #"\s+at the rate\s+"#, with: "@", options: [.regularExpression, .caseInsensitive])
        return result
    }

    private static let notANameStart: Set<String> = [
        "a", "an", "the", "this", "that", "one", "each", "every", "my", "your", "his", "her", "its", "our",
        "their", "red", "blue", "green", "black", "white", "small", "big", "another", "no", "any", "single", "ek",
    ]

    private static let domainPattern = try! NSRegularExpression(pattern: #"\b[a-z0-9][a-z0-9-]*(?:\.[a-z0-9-]+)+\b"#, options: [.caseInsensitive])

    /// Replaces a heard address with the known one it sounds like, when the
    /// match is close enough to be sure ("perch.versal.app" → "perch.vercel.app").
    static func fixDomains(_ text: String) -> String {
        let known = knownNames.filter { $0.contains(".") }.map { $0.lowercased() }
        guard !known.isEmpty else { return text }
        let ns = text as NSString
        var result = text
        for m in domainPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let heard = ns.substring(with: m.range).lowercased()
            if known.contains(heard) { continue }
            // Only things shaped like web addresses, not "3.5" or "notes.txt".
            guard let tld = heard.split(separator: ".").last, tld.allSatisfy(\.isLetter),
                  tlds.split(separator: "|").contains(tld) else { continue }
            if let best = closest(heard, in: known) {
                Log.write("speech fix: \(heard) → \(best)")
                result = (result as NSString).replacingCharacters(in: m.range, with: best)
            }
        }
        return result
    }

    /// The known name that sounds most like `heard`, if it's close.
    static func closest(_ heard: String, in known: [String]) -> String? {
        let h = soundKey(heard)
        var best: (String, Double)?
        for k in known {
            let key = soundKey(k)
            let d = Double(levenshtein(h, key)) / Double(max(h.count, key.count, 1))
            let spelled = Double(levenshtein(heard, k)) / Double(max(heard.count, k.count, 1))
            let score = min(d, spelled)
            if score < (best?.1 ?? .infinity) { best = (k, score) }
        }
        guard let best, best.1 <= 0.25 else { return nil }
        return best.0
    }

    /// A rough "how it sounds" spelling: letters that recognizers swap for
    /// one another collapse to one (c/k/q/s/z, v/w/b, ph/f, double letters).
    static func soundKey(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "www.", with: "")
        for (a, b) in [("ph", "f"), ("ck", "k"), ("ee", "i"), ("ea", "i"), ("oo", "u"), ("ou", "u"), ("ai", "e"), ("ay", "e")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        for ch in t {
            let c: Character
            switch ch {
            case "c", "k", "q", "s", "z", "x": c = "k"
            case "v", "w", "b": c = "v"
            case "y": c = "i"
            case "a", "e", "i", "o", "u": c = "a"
            case "d", "t": c = "t"
            case "g", "j": c = "j"
            default: c = ch
            }
            if out.last != c { out.append(c) }
        }
        return out
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    // MARK: Browser history

    private static func readBrowserSites(limit: Int) -> [String] {
        let support = NSHomeDirectory() + "/Library/Application Support/"
        let profiles = [
            "BraveSoftware/Brave-Browser", "Google/Chrome", "Arc/User Data", "Microsoft Edge",
            "Chromium", "Vivaldi", "com.operasoftware.Opera", "Dia/User Data", "Comet/User Data",
        ]
        let fm = FileManager.default
        var counts: [String: Int] = [:]
        for base in profiles {
            let dir = support + base
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for profile in entries where profile == "Default" || profile.hasPrefix("Profile ") {
                let path = dir + "/" + profile + "/History"
                guard fm.fileExists(atPath: path) else { continue }
                for (host, n) in hosts(inHistory: path) { counts[host, default: 0] += n }
            }
        }
        let skip = ["localhost", "127.0.0.1", "newtab", "accounts.google.com", "consent.google.com"]
        let ranked = counts
            .filter { !skip.contains($0.key) && $0.key.contains(".") && !$0.key.allSatisfy { $0.isNumber || $0 == "." } }
            .sorted { $0.value > $1.value }
        // Your own deployments are the names a recognizer has never heard,
        // so they're kept even when they aren't among the most visited.
        let hosting = [".vercel.app", ".netlify.app", ".github.io", ".pages.dev", ".onrender.com", ".fly.dev", ".railway.app", ".web.app", ".framer.website"]
        let own = ranked.filter { r in hosting.contains { r.key.hasSuffix($0) } && !r.key.contains("--") }.prefix(20).map(\.key)
        var out = Array(own)
        for r in ranked where out.count < limit + own.count && !out.contains(r.key) { out.append(r.key) }
        return out
    }

    /// The browser keeps its history database locked, so read a copy.
    private static func hosts(inHistory path: String) -> [String: Int] {
        let copy = NSTemporaryDirectory() + "peek-history-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: copy) }
        guard (try? FileManager.default.copyItem(atPath: path, toPath: copy)) != nil else { return [:] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(copy, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT url, visit_count FROM urls WHERE visit_count > 1 ORDER BY visit_count DESC LIMIT 3000"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            let url = String(cString: c)
            guard url.hasPrefix("http"), var host = URL(string: url)?.host?.lowercased() else { continue }
            if host.hasPrefix("www.") { host.removeFirst(4) }
            out[host, default: 0] += Int(sqlite3_column_int(stmt, 1))
        }
        return out
    }
}
