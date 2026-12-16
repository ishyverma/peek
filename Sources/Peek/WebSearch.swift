import Foundation

/// Looks things up on the web without opening a browser: Peek searches,
/// reads the top pages, and hands their text to the model, so it can learn
/// how to do something ("how do I remove a background in Figma") and then do it.
///
/// Uses DuckDuckGo's HTML results, so no account or key is needed.
enum WebSearch {
    struct Result { let title: String; let url: String; let snippet: String }

    private static let agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.httpAdditionalHeaders = ["User-Agent": agent, "Accept-Language": "en-US,en;q=0.9"]
        return URLSession(configuration: c)
    }()

    /// Search results plus the readable text of the top pages, ready for the model.
    static func lookup(_ query: String, pages: Int = 2) async -> String {
        let t0 = CFAbsoluteTimeGetCurrent()
        let results = (try? await search(query)) ?? []
        guard !results.isEmpty else {
            Log.write("web search found nothing: \(query)")
            return "Web search for \"\(query)\" returned nothing. Carry on with what you know."
        }
        // Video pages have no readable steps; read articles and docs.
        let readable = results.filter { r in !["youtube.com", "youtu.be", "tiktok.com", "instagram.com"].contains { r.url.contains($0) } }
        let texts = await withTaskGroup(of: (Int, String).self) { group in
            for (i, r) in readable.prefix(pages).enumerated() {
                group.addTask { (i, (try? await pageText(r.url)) ?? "") }
            }
            var out = Array(repeating: "", count: min(pages, readable.count))
            for await (i, t) in group { out[i] = t }
            return out
        }
        var s = "Web search for \"\(query)\":\n"
        for (i, r) in results.prefix(6).enumerated() {
            s += "\(i + 1). \(r.title) (\(r.url))\n   \(r.snippet)\n"
        }
        for (i, t) in texts.enumerated() where !t.isEmpty {
            s += "\nPage \"\(readable[i].title)\":\n\(t)\n"
        }
        Log.write("web search \"\(query)\": \(results.count) results, read \(texts.filter { !$0.isEmpty }.count) pages in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
        return s
    }

    static func search(_ query: String) async throws -> [Result] {
        var req = URLRequest(url: URL(string: "https://html.duckduckgo.com/html/")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "q", value: query)]
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)
        let (data, _) = try await session.data(for: req)
        let html = String(decoding: data, as: UTF8.self)

        let link = try NSRegularExpression(pattern: #"class="result__a" href="([^"]+)"[^>]*>(.*?)</a>"#, options: [.dotMatchesLineSeparators])
        let snip = try NSRegularExpression(pattern: #"class="result__snippet"[^>]*>(.*?)</a>"#, options: [.dotMatchesLineSeparators])
        let ns = html as NSString
        let links = link.matches(in: html, range: NSRange(location: 0, length: ns.length))
        let snips = snip.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [Result] = []
        for (i, m) in links.enumerated() {
            var url = decode(ns.substring(with: m.range(at: 1)))
            // Sometimes links go through DuckDuckGo's redirect: unwrap it.
            if url.contains("duckduckgo.com/l/"), let c = URLComponents(string: url.hasPrefix("//") ? "https:" + url : url),
               let real = c.queryItems?.first(where: { $0.name == "uddg" })?.value { url = real }
            if url.contains("duckduckgo.com/y.js") { continue } // ads
            let title = plain(ns.substring(with: m.range(at: 2)))
            let snippet = i < snips.count ? plain(ns.substring(with: snips[i].range(at: 1))) : ""
            out.append(Result(title: title, url: url, snippet: snippet))
        }
        return out
    }

    /// A page's readable text: scripts, styles and navigation removed, capped in length.
    static func pageText(_ url: String, limit: Int = 3500) async throws -> String {
        guard let u = URL(string: url) else { return "" }
        let (data, resp) = try await session.data(from: u)
        guard (resp as? HTTPURLResponse)?.statusCode ?? 0 < 400,
              ((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "text/html").contains("html") else { return "" }
        var html = String(decoding: data.prefix(1_500_000), as: UTF8.self)
        // Prefer the article body when the page marks one.
        for tag in ["article", "main"] {
            if let r = html.range(of: "<\(tag)[\\s>][\\s\\S]*</\(tag)>", options: .regularExpression) { html = String(html[r]); break }
        }
        for tag in ["script", "style", "noscript", "svg", "nav", "header", "footer", "aside", "form"] {
            html = html.replacingOccurrences(of: "<\(tag)[\\s\\S]*?</\(tag)>", with: " ", options: [.regularExpression, .caseInsensitive])
        }
        // Keep list items and headings on their own lines: they're usually the steps.
        html = html.replacingOccurrences(of: "<(li|h[1-6]|p|br|tr)[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        var text = plain(html)
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression)
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }

    private static func plain(_ html: String) -> String {
        decode(html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decode(_ s: String) -> String {
        var t = s
        for (a, b) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#x27;", "'"), ("&#39;", "'"), ("&nbsp;", " "), ("&rsquo;", "'"), ("&ldquo;", "\""), ("&rdquo;", "\""), ("&hellip;", "…"), ("&mdash;", "—")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        return t
    }
}
