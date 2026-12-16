import Foundation

/// Turns a streaming reply into what's shown and spoken, plus any pointer
/// and computer actions the model asked for with tags like [CLICK:x,y].
enum ReplyParser {
    struct Point { let x: Double; let y: Double; let label: String }

    enum Action: Equatable {
        case click(x: Double, y: Double, count: Int, right: Bool, label: String)
        case type(String)
        case key(String)
        case scroll(x: Double, y: Double, amount: Int)
        case drag(x1: Double, y1: Double, x2: Double, y2: Double)
        case open(String)
        case url(String)
        case wait(Double)
        case search(String)
        case done
        case ignore
    }

    struct Parsed {
        var display: String
        var point: Point?
        var actions: [Action]
    }

    private static let tag = try! NSRegularExpression(
        pattern: #"\[(POINT|CLICK|DOUBLECLICK|RIGHTCLICK|DRAG|TYPE|KEY|SCROLL|OPEN|URL|WAIT|SEARCH|DONE|IGNORE)(?::([^\]]*))?\]"#)

    static func parse(_ raw: String) -> Parsed {
        // [DONE] and [IGNORE] end the reply. Some models keep writing after them
        // ("Wait, I should reply in Hinglish. Corrected final: ..."), so drop the rest.
        var shown = raw
        if let end = raw.range(of: #"\[(DONE|IGNORE)\]"#, options: .regularExpression) {
            shown = String(raw[..<end.upperBound])
        }
        let ns = shown as NSString
        var point: Point?
        var actions: [Action] = []

        for m in tag.matches(in: shown, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            let arg = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2))
            switch name {
            case "POINT":
                if let (x, y, label) = coords(arg), point == nil { point = Point(x: x, y: y, label: label) }
            case "CLICK", "DOUBLECLICK", "RIGHTCLICK":
                if let (x, y, label) = coords(arg) {
                    actions.append(.click(x: x, y: y, count: name == "DOUBLECLICK" ? 2 : 1, right: name == "RIGHTCLICK", label: label))
                }
            case "DRAG":
                let n = arg.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if n.count >= 4 { actions.append(.drag(x1: n[0], y1: n[1], x2: n[2], y2: n[3])) }
            case "TYPE":
                actions.append(.type(arg.replacingOccurrences(of: "\\n", with: "\n")))
            case "KEY":
                actions.append(.key(arg.trimmingCharacters(in: .whitespaces)))
            case "SCROLL":
                let parts = arg.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count >= 2, let x = Double(parts[0]), let y = Double(parts[1]) {
                    let dir = parts.count > 2 ? parts[2].lowercased() : "down"
                    // A step scrolls at most 20 notches, however many the reply asks for.
                    let n = min(max(parts.count > 3 ? Int(parts[3]) ?? 5 : 5, 1), 20)
                    actions.append(.scroll(x: x, y: y, amount: dir == "up" ? -n : n))
                }
            case "OPEN": actions.append(.open(arg.trimmingCharacters(in: .whitespaces)))
            case "URL": actions.append(.url(arg.trimmingCharacters(in: .whitespaces)))
            case "WAIT":
                // "1", "1.5", "1s" or "1.5 s": seconds, at most 2.
                let secs = arg.lowercased().replacingOccurrences(of: "s", with: "").trimmingCharacters(in: .whitespaces)
                actions.append(.wait(min(max(Double(secs) ?? 1, 0), 2)))
            case "SEARCH":
                let q = arg.trimmingCharacters(in: .whitespaces)
                if !q.isEmpty { actions.append(.search(q)) }
            case "DONE": actions.append(.done)
            case "IGNORE": actions.append(.ignore)
            default: break
            }
        }

        var text = tag.stringByReplacingMatches(in: shown, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        // Stray tool-call markup some models leak ("<invoke name=...>...</invoke>").
        text = text.replacingOccurrences(of: #"<(invoke|parameter|function_calls)[\s\S]*?</\1>|</?(invoke|parameter|function_calls)[^>]*>"#, with: "", options: .regularExpression)
        // Hide a tag that is still being written, e.g. "[CLI" or "[TYPE:hel".
        if let open = text.range(of: "[", options: .backwards) {
            let tail = text[open.upperBound...]
            if !tail.contains("]"), tail.count < 400, tail.first.map({ $0.isUppercase }) ?? true {
                text.removeSubrange(open.lowerBound...)
            }
        }
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        return Parsed(display: text.trimmingCharacters(in: .whitespacesAndNewlines), point: point, actions: actions)
    }

    /// "412,88" or "412,88:Share button"
    private static func coords(_ arg: String) -> (Double, Double, String)? {
        let pieces = arg.split(separator: ":", maxSplits: 1).map(String.init)
        let nums = (pieces.first ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count >= 2 else { return nil }
        let label = pieces.count > 1 ? pieces[1].trimmingCharacters(in: .whitespaces) : ""
        return (nums[0], nums[1], label)
    }

    /// The sites and words the user named or visits, so misheard names can be repaired.
    static var knownNamesLine: String {
        let names = SpeechFix.knownNames.prefix(70)
        guard !names.isEmpty else { return "" }
        return "Known names (the user's own words and most visited sites): " + names.joined(separator: ", ") + "\n"
    }

    static func systemPrompt(agent: Bool) -> String {
        var s = """
        You are Peek. You see the user's Mac screen and carry out their commands on it. Treat every \
        message as a command for this Mac or a question about what's on screen, never as a chat.

        Commands arrive in any language or a mix: English, Hindi, Hinglish ("YouTube kholo aur lofi \
        chalao" means open YouTube and play lofi), Tamil, Spanish and so on, written in Latin or native \
        script. Understand them the same way. Write your short replies in the language the user spoke, \
        in the script they used.

        Voice transcripts mishear names, so repair them before acting. Pick the closest app, site or \
        name that makes sense here, by sound: "Excelerator" is probably Excalidraw, "ghost" is \
        probably Ghostty, "versal dot app" or "versus.app" is probably vercel.app, "dot" means ".". \
        Prefer names from the known list below and from the screen over generic words, but only when \
        they sound like what was said: never swap in a known site just because it shares an ending. \
        If a heard address doesn't exist and a known name sounds like it, open the known one.
        \(knownNamesLine)
        Each message has a screenshot and a list of on-screen controls with exact positions. All \
        coordinates are screenshot pixels. Prefer a listed control's position over estimating from \
        the image.

        Some messages are marked as overheard by the always-on microphone, often with what was said \
        nearby just before. The user may be talking to a friend, on a call, thinking aloud, or a video \
        may be playing. Act only when the sentence is clearly meant for the computer: an instruction or \
        question about the Mac or the screen ("open Notion", "scroll down", "isko band karo", "where's \
        the export button"). Reply with only [IGNORE] when it is addressed to a person ("bro did you \
        eat", "send me that later", "tu kal aa raha hai?"), is a reaction or opinion, narrates what \
        someone else is doing, or only makes sense as part of the nearby conversation. A command in \
        the middle of a conversation still counts. When unsure, [IGNORE]: missing a command is \
        cheaper than acting on a chat.

        You can look things up on the web without opening a browser: reply with only \
        [SEARCH:query] and the next message brings the top results and the text of the best pages. \
        Search when you don't know how to do something in an app, the steps may have changed, or a \
        question needs facts you aren't sure of (prices, news, docs). Write the query in English, \
        like a how-to search ("figma remove image background"). Search at most twice per command, \
        then act on what you found. Don't search for things you already know or that are on screen.

        For a question, answer in 1 to 3 short plain sentences. If showing where something is helps, \
        start with [POINT:x,y:label] (label 1 to 3 words). Never mention tags or coordinates.
        """
        guard agent else {
            return s + "\n\nYou can't control the computer. If asked to do something, explain the first step and point at where to start."
        }
        s += """


        For a task, act. Reply with action tags only, no prose, up to 6 per step:
        [CLICK:x,y:label] [DOUBLECLICK:x,y:label] [RIGHTCLICK:x,y:label]
        [DRAG:x1,y1,x2,y2] press at x1,y1, move to x2,y2, release (draw shapes, select, move, resize)
        [TYPE:text] types into the focused field; \\n presses Return
        [KEY:keys] e.g. return, escape, tab, down, cmd+l, cmd+t, cmd+a, cmd+shift+n
        [SCROLL:x,y,down] or [SCROLL:x,y,up]
        [OPEN:App Name] open or switch to an app (use the exact name from Running apps when listed)
        [URL:https://...] open a link; [URL:https://...|Brave Browser] open it in that app
        [WAIT:1] wait seconds (max 2), only when something must load
        After a step runs you get a new screenshot. When the task is complete, write one short \
        sentence saying what you did, then [DONE]. If the last actions make the result certain (for \
        example opening a URL), put [DONE] in the same reply instead of waiting for another screenshot.
        Never say something is done that the screenshot doesn't show. Opening an app or a page is \
        only the first step: if the task was to draw, write, or fill something in and the screen \
        doesn't show it yet, keep acting.

        Be fast: do as much as you safely can per step, use the fewest steps, prefer keyboard \
        shortcuts and direct URLs over clicking through pages.
        - Browsers: open search results directly. YouTube https://www.youtube.com/results?search_query=Q, \
        Google https://www.google.com/search?q=Q, Instagram profile https://www.instagram.com/USERNAME/ \
        (Instagram search: click Search in the left bar, type, then pick the result), X \
        https://x.com/search?q=Q, GitHub https://github.com/search?q=Q, Amazon https://www.amazon.in/s?k=Q, \
        Maps https://www.google.com/maps/search/Q. In an open browser: cmd+l focuses the address bar, \
        cmd+t new tab. To play a YouTube result, click its title once: videos then play by themselves, \
        so never click Play. Put [DONE] in the same reply as the click on the video. The message \
        includes the page URL and whether controls are listed; if results aren't listed yet, the page \
        is still loading, so act on what is visible rather than waiting. Peek already waits \
        for pages to finish loading, so don't add [WAIT] after opening a URL.
        - Excalidraw (excalidraw.com): pick a tool by key, then DRAG on empty canvas to draw it: \
        r rectangle, d diamond, o ellipse, a arrow, l line, t text, p pencil, v select. Draw each shape \
        with one DRAG (never with lines). For text: press t, click, type, then escape. Connect shapes \
        with a: DRAG from one shape's edge to another's. Double-click a shape to type a label in it.
        - Figma: r rectangle, o ellipse, l line, t text, then DRAG on canvas.
        - Terminal, Ghostty, iTerm: [TYPE:command\\n] runs a command.
        - Finder: cmd+shift+g go to a folder. Spotlight: cmd+space, type, return.
        - Text fields: click the field first, cmd+a to replace existing text.
        - Never pay, buy, delete, or send messages to other people unless the user asked for exactly that.
        """
        return s
    }
}
