import AppKit

/// Hold-to-talk on the fn (globe) key. fn on its own is not a hotkey macOS
/// can register, so this watches modifier changes system-wide (needs
/// Accessibility). Pressing any other key while fn is down (fn+arrow,
/// fn+F5...) cancels, so normal fn shortcuts keep working.
@MainActor
final class FnKey {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    var onCancel: (() -> Void)?

    private var monitors: [Any] = []
    private var down = false
    private var spoiled = false

    func start() {
        stop()
        Log.write("fn monitor started, accessibility trusted=\(AXIsProcessTrusted())")
        let flags: (NSEvent) -> Void = { [weak self] e in self?.flagsChanged(e) }
        let key: (NSEvent) -> Void = { [weak self] _ in self?.otherKey() }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: key) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { key($0); return $0 }) { monitors.append(m) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        down = false
    }

    private func flagsChanged(_ e: NSEvent) {
        if e.keyCode == 63 { Log.write("fn flagsChanged: fn=\(e.modifierFlags.contains(.function)) flags=\(e.modifierFlags.rawValue)") }
        let fn = e.modifierFlags.contains(.function)
        let others = !e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if e.keyCode == 63, fn, !down {           // 63 = fn / globe
            down = true
            spoiled = others
            if !others { onDown?() }
        } else if down, !fn {
            down = false
            if spoiled { return }
            onUp?()
        } else if down, others, !spoiled {
            spoil()
        }
    }

    private func otherKey() {
        if down, !spoiled { spoil() }
    }

    private func spoil() {
        spoiled = true
        onCancel?()
    }
}
