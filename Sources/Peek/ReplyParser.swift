import Foundation

/// The model can point at things with `[POINT:x,y:label]` using pixel
/// coordinates in the screenshot. This pulls the tag out of a streaming
/// reply and hides half-written tags so they never flash on screen.
enum ReplyParser {
    struct Point { let x: Double; let y: Double; let label: String }

    private static let pointTag = try! NSRegularExpression(
        pattern: #"\[POINT:\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*(?::\s*([^\]]*))?\]"#)
    private static let anyTag = try! NSRegularExpression(pattern: #"\[POINT:[^\]]*\]"#)

    static func parse(_ raw: String) -> (display: String, point: Point?) {
        let ns = raw as NSString
        var point: Point?
        if let m = pointTag.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let x = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let y = Double(ns.substring(with: m.range(at: 2))) ?? 0
            let label = m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3))
            point = Point(x: x, y: y, label: label.trimmingCharacters(in: .whitespaces))
        }
        var text = anyTag.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: ns.length), withTemplate: "")

        // Drop a trailing, not-yet-closed "[POINT..." fragment.
        if let open = text.range(of: "[", options: .backwards) {
            let tail = String(text[open.lowerBound...])
            if !tail.contains("]") {
                let probe = "[POINT:"
                if tail.hasPrefix(probe) || probe.hasPrefix(tail) { text.removeSubrange(open.lowerBound...) }
            }
        }
        // Collapse the gap a removed tag leaves behind.
        text = text.replacingOccurrences(of: "  ", with: " ")
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), point)
    }

    static func systemPrompt(shot: Shot?) -> String {
        var s = """
        You are Peek, a fast, friendly assistant that lives next to the user's cursor on macOS.
        Answer in 1 to 3 short sentences unless the user asks for more. Replies may be read aloud, \
        so prefer plain sentences over lists, tables or code unless they are asked for.
        """
        if let shot {
            s += """

            You can see a screenshot of the user's current screen, \(shot.width)x\(shot.height) pixels. \
            Use it to answer. When showing the user where something is would help (a button, a menu, \
            a field), start your reply with exactly one tag [POINT:x,y:label], where x,y are the pixel \
            coordinates of that element's center in the screenshot and label names it in 1 to 3 words. \
            Example: [POINT:412,88:Share button] Click Share, then choose Copy Link. \
            Always follow the tag with your spoken answer. Never mention the tag or coordinates.
            """
        }
        return s
    }
}
