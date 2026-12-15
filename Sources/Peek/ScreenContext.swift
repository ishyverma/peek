import AppKit
import ApplicationServices

/// What the screen is made of, read through Accessibility: the front app,
/// its window, and the buttons, links and fields in it with exact positions.
/// Sent with the screenshot so the model clicks real controls instead of
/// guessing pixels, and knows which app it's in.
enum ScreenContext {
    struct Element {
        let role: String
        let label: String
        let center: CGPoint   // global, top-left origin (CG coordinates)
    }

    struct Snapshot {
        let app: String
        let window: String
        let running: [String]
        let elements: [Element]
        var url: String? = nil
    }

    private static let chromium: Set<String> = [
        "com.brave.Browser", "com.google.Chrome", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]
    private static var enabledWebAX = Set<pid_t>()
    private static let lock = NSLock()

    private static let wanted: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "field", "AXTextArea": "text area",
        "AXSearchField": "search", "AXComboBox": "field", "AXCheckBox": "checkbox",
        "AXRadioButton": "option", "AXPopUpButton": "menu", "AXMenuButton": "menu",
        "AXTab": "tab", "AXRadioGroup": "group", "AXSlider": "slider", "AXMenuBarItem": "menu",
        "AXDisclosureTriangle": "toggle", "AXSwitch": "switch",
    ]

    /// Reads the front app within a strict time budget so it never slows a step.
    static func read(budget: TimeInterval = 0.15, maxElements: Int = 90) -> Snapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let mine = ProcessInfo.processInfo.processIdentifier
        guard let front = NSWorkspace.shared.menuBarOwningApplication ?? NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != mine else { return nil }
        let pid = front.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)

        // Chromium browsers only build their web page tree when asked.
        if let id = front.bundleIdentifier, chromium.contains(id) {
            lock.lock()
            let fresh = enabledWebAX.insert(pid).inserted
            lock.unlock()
            if fresh { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
        }

        var windowTitle = ""
        var root: AXUIElement = app
        if let w: AXUIElement = attr(app, kAXFocusedWindowAttribute) {
            root = w
            windowTitle = attr(w, kAXTitleAttribute) ?? ""
        }

        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != mine }
            .compactMap(\.localizedName)

        let deadline = CFAbsoluteTimeGetCurrent() + budget
        var queue: [AXUIElement] = [root]
        // The menu bar is useful too ("File", "Edit"...), but after the window.
        if let bar: AXUIElement = attr(app, kAXMenuBarAttribute) { queue.append(bar) }
        var found: [Element] = []
        var seen = Set<String>()
        var i = 0
        let names = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                     kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, "AXPlaceholderValue"] as CFArray

        while i < queue.count, found.count < maxElements, CFAbsoluteTimeGetCurrent() < deadline, i < 6000 {
            let el = queue[i]
            i += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, names, [], &values) == .success,
                  let v = values as? [AnyObject], v.count == 8 else { continue }
            if let kids = v[6] as? [AXUIElement] { queue.append(contentsOf: kids) }
            guard let role = v[0] as? String, let kind = wanted[role] else { continue }

            var label = [v[1], v[2], v[7]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            if label.isEmpty, kind != "field", kind != "search", kind != "text area" { continue }
            if let value = v[3] as? String, !value.isEmpty, kind == "field" || kind == "search" || kind == "text area" {
                label += label.isEmpty ? "value: \(value.prefix(40))" : " (value: \(value.prefix(40)))"
            }
            guard let center = frameCenter(v[4], v[5]) else { continue }
            let key = "\(kind)|\(label)|\(Int(center.x / 4))|\(Int(center.y / 4))"
            guard seen.insert(key).inserted else { continue }
            found.append(Element(role: kind, label: String(label.prefix(60)), center: center))
        }
        return Snapshot(app: front.localizedName ?? "", window: windowTitle, running: running, elements: found,
                        url: page()?.url)
    }

    /// The front browser page's URL and whether it has finished loading, from
    /// its accessibility web area (Chromium browsers and Safari report both).
    static func page() -> (url: String, loaded: Bool)? {
        guard let front = NSWorkspace.shared.menuBarOwningApplication ?? NSWorkspace.shared.frontmostApplication else { return nil }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let w: AXUIElement = attr(app, kAXFocusedWindowAttribute) else { return nil }
        var queue = [w]
        var i = 0
        while i < queue.count, i < 600 {
            let el = queue[i]
            i += 1
            if (attr(el, kAXRoleAttribute) as String?) == "AXWebArea" {
                let url = (attr(el, "AXURL") as URL?)?.absoluteString ?? ""
                let loaded = (attr(el, "AXLoaded") as Bool?) ?? true
                return (url, loaded)
            }
            if let kids: [AXUIElement] = attr(el, kAXChildrenAttribute) { queue.append(contentsOf: kids) }
        }
        return nil
    }

    /// After opening a link: waits until the front page is the new one and
    /// has finished loading. Returns false if there's no browser page to watch.
    static func waitForPage(host: String?, previousURL: String?, limit: Double) async -> Bool {
        let start = CFAbsoluteTimeGetCurrent()
        var sawPage = false
        while CFAbsoluteTimeGetCurrent() - start < limit {
            if let p = page() {
                sawPage = true
                let isNew = host.map { h in p.url.contains(h) } ?? (p.url != previousURL)
                if isNew, p.loaded, !p.url.isEmpty { return true }
            }
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
        return sawPage
    }

    /// Text for the model, with positions in the screenshot's pixels.
    static func describe(_ s: Snapshot, shot: Shot) -> String {
        var out = "Front app: \(s.app)"
        if !s.window.isEmpty { out += ", window \u{201C}\(s.window.prefix(80))\u{201D}" }
        if let url = s.url, !url.isEmpty { out += ", page \(url.prefix(160))" }
        out += ".\nRunning apps: \(s.running.prefix(25).joined(separator: ", ")).\n"
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var lines: [String] = []
        for e in s.elements {
            // CG (top-left) -> AppKit (bottom-left) -> screenshot pixels
            let appKit = CGPoint(x: e.center.x, y: primaryHeight - e.center.y)
            guard shot.screenFrame.contains(appKit) else { continue }
            let px = (appKit.x - shot.screenFrame.minX) / shot.screenFrame.width * Double(shot.width)
            let py = (shot.screenFrame.maxY - appKit.y) / shot.screenFrame.height * Double(shot.height)
            lines.append("\(e.role) \u{201C}\(e.label)\u{201D} \(Int(px)),\(Int(py))")
        }
        if !lines.isEmpty {
            out += "Controls on screen (type, label, x,y in screenshot pixels; prefer these exact positions):\n"
            out += lines.joined(separator: "\n") + "\n"
        }
        return out
    }

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    private static func frameCenter(_ pos: AnyObject, _ size: AnyObject) -> CGPoint? {
        guard CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        guard s.width > 2, s.height > 2 else { return nil }
        return CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
    }
}
