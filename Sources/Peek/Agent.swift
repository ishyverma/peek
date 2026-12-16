import AppKit
import Carbon.HIToolbox

/// Performs the model's actions with real mouse and keyboard events.
/// Needs Accessibility permission.
@MainActor
enum Executor {
    /// Stamped on every event Peek posts, so its own Escape never stops it.
    nonisolated static let marker: Int64 = 0x5045_454B

    static var isTrusted: Bool { AXIsProcessTrusted() }

    @discardableResult
    static func requestTrust() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func describe(_ a: ReplyParser.Action) -> String {
        switch a {
        case let .click(_, _, count, right, label):
            let verb = right ? "Right-clicking" : count == 2 ? "Double-clicking" : "Clicking"
            return label.isEmpty ? verb : "\(verb) \(label)"
        case let .type(t): return "Typing \u{201C}\(t.count > 28 ? String(t.prefix(28)) + "…" : t)\u{201D}"
        case let .key(k): return "Pressing \(prettyKey(k))"
        case .scroll: return "Scrolling"
        case .drag: return "Drawing"
        case let .open(app): return "Opening \(app)"
        case let .url(u):
            let parts = u.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            let host = URL(string: parts[0])?.host?.replacingOccurrences(of: "www.", with: "") ?? parts[0]
            return parts.count > 1 ? "Opening \(host) in \(parts[1])" : "Opening \(host)"
        case .wait: return "Waiting"
        case let .search(q): return "Searching the web for \u{201C}\(q)\u{201D}"
        case .done: return "Done"
        case .ignore: return ""
        }
    }

    /// "cmd+shift+n" → "⌘⇧N", "escape" → "Escape", the way macOS menus write it.
    static func prettyKey(_ combo: String) -> String {
        let symbols = ["cmd": "⌘", "command": "⌘", "shift": "⇧", "opt": "⌥", "option": "⌥", "alt": "⌥", "ctrl": "⌃", "control": "⌃", "fn": "fn "]
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        guard let last = parts.last else { return combo }
        let mods = parts.dropLast().map { symbols[$0] ?? $0 }.joined()
        let key = last.count == 1 ? last.uppercased() : last.prefix(1).uppercased() + last.dropFirst()
        return mods + key
    }

    /// `p` is in AppKit coordinates (bottom-left origin).
    static func click(at p: CGPoint, count: Int, right: Bool) async {
        let cg = toCG(p)
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: cg, mouseButton: .left)?.peekPost()
        try? await Task.sleep(nanoseconds: 40_000_000)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
            right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for i in 1...max(1, count) {
            let d = CGEvent(mouseEventSource: src, mouseType: down, mouseCursorPosition: cg, mouseButton: button)
            let u = CGEvent(mouseEventSource: src, mouseType: up, mouseCursorPosition: cg, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            d?.peekPost()
            try? await Task.sleep(nanoseconds: 25_000_000)
            u?.peekPost()
            if i < count { try? await Task.sleep(nanoseconds: 60_000_000) }
        }
    }

    /// Press, glide, release: enough intermediate points for apps that draw on drag.
    static func drag(from a: CGPoint, to b: CGPoint) async {
        let src = CGEventSource(stateID: .hidSystemState)
        let p1 = toCG(a), p2 = toCG(b)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p1, mouseButton: .left)?.peekPost()
        try? await Task.sleep(nanoseconds: 30_000_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left)?.peekPost()
        let steps = 12
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let p = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?.peekPost()
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left)?.peekPost()
        try? await Task.sleep(nanoseconds: 40_000_000)
    }

    static func type(_ text: String) async {
        let src = CGEventSource(stateID: .hidSystemState)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if line.offset > 0 { await key("return") }
            let utf16 = Array(String(line.element).utf16)
            var i = 0
            while i < utf16.count {
                let chunk = Array(utf16[i..<min(i + 16, utf16.count)])
                for keyDown in [true, false] {
                    let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: keyDown)
                    e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    e?.peekPost()
                }
                i += 16
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
        }
    }

    static func key(_ combo: String) async {
        // Models sometimes write symbols: "⌘L", "⌘+⇧+N". Spell them out first.
        var spelled = combo.lowercased().replacingOccurrences(of: " ", with: "")
        for (sym, name) in [("⌘", "cmd+"), ("⇧", "shift+"), ("⌥", "opt+"), ("⌃", "ctrl+")] {
            spelled = spelled.replacingOccurrences(of: sym, with: name)
        }
        let parts = spelled.split(separator: "+").map(String.init)
        guard let last = parts.last, let code = keyCodes[last] else {
            Log.write("unknown key, not pressed: \(combo)")
            return
        }
        var flags: CGEventFlags = []
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: down)
            e?.flags = flags
            e?.peekPost()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    static func scroll(at p: CGPoint, amount: Int) async {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: toCG(p), mouseButton: .left)?.peekPost()
        for _ in 0..<abs(amount) {
            CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: Int32(amount > 0 ? -3 : 3), wheel2: 0, wheel3: 0)?
                .peekPost()
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
    }

    static func open(app name: String) async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", name]
        try? p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { Log.write("couldn't open app: \(name)") }
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    /// "https://..." or "https://...|App Name" to open it in a specific browser.
    static func open(url s: String) async {
        let parts = s.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let link = parts[0].contains("://") ? parts[0] : "https://\(parts[0])"
        if parts.count > 1 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", parts[1], link]
            try? p.run()
            p.waitUntilExit()
            // That browser isn't installed: open the link in the default one instead.
            if p.terminationStatus != 0, let u = URL(string: link) {
                Log.write("couldn't open \(parts[1]), using the default browser")
                NSWorkspace.shared.open(u)
            }
        } else if let u = URL(string: link) {
            NSWorkspace.shared.open(u)
        }
        try? await Task.sleep(nanoseconds: 150_000_000) // then Peek waits for the page to stop changing
    }

    private static func toCG(_ p: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    private static let keyCodes: [String: Int] = {
        var m: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
            "escape": kVK_Escape, "esc": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete,
            "forwarddelete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End,
            "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, ";": kVK_ANSI_Semicolon,
            "'": kVK_ANSI_Quote, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "`": kVK_ANSI_Grave, "\\": kVK_ANSI_Backslash,
        ]
        let fkeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (i, k) in fkeys.enumerated() { m["f\(i + 1)"] = k }
        return m
    }()
}

private extension CGEvent {
    func peekPost() {
        setIntegerValueField(.eventSourceUserData, value: Executor.marker)
        post(tap: .cghidEventTap)
    }
}
