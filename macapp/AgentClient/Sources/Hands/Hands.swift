import AppKit
import Carbon.HIToolbox

@MainActor
final class Hands {
    /// The app and this helper: never in a picture.
    private let own: Set<pid_t>
    private let host: pid_t?
    private let eyes: Eyes
    private let pointer = PointerRing()
    private let watch = PersonWatch()

    nonisolated init() {
        let host = ProcessInfo.processInfo.environment["OPENAGENT_HOST_PID"].flatMap { pid_t($0) }
        self.host = host
        own = Set([getpid(), host].compactMap { $0 })
        eyes = Eyes(without: own)
    }

    nonisolated static func write(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }

    func perform(_ r: [String: Any]) async -> [String: Any] {
        let point = CGPoint(x: number(r["x"]), y: number(r["y"]))
        do {
            switch r["do"] as? String {
            case "ready":
                let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: r["ask"] as? Bool ?? false] as CFDictionary
                var screen = CGPreflightScreenCaptureAccess()
                if !screen, r["ask"] as? Bool == true { screen = CGRequestScreenCaptureAccess() }
                return ["ok": true, "accessibility": AXIsProcessTrustedWithOptions(ask), "screen": screen]
            case "begin":
                if r["hide"] as? Bool == true { await stepAside() }
                watch.start()
                return ["ok": true]
            case "end":
                Input.letGo()
                eyes.film.rest()
                watch.stop()
                pointer.hide()
                return ["ok": true]
            case "look":
                var seen = try await eyes.look(side: Int(number(r["side"], 1408)), settle: number(r["settle"]) / 1000, film: r["film"] as? Bool ?? false)
                seen["ok"] = true
                seen["front"] = Finder.front()
                return seen
            case "film":
                try await eyes.roll()
                return ["ok": true]
            case "at": return Finder.under(point).merging(["ok": true]) { a, _ in a }
            case "focus": return ["ok": true, "element": Finder.focused(), "front": Finder.front()]
            case "games": return ["ok": true, "games": Finder.games()]
            case "activate":
                guard await Finder.activate(pid_t(number(r["pid"]))) else { return ["ok": false, "error": "the game did not come to the front"] }
            case "menu": return ["ok": true, "open": Finder.menuIsOpen()]
            case "show":
                pointer.show(at: point, label: r["label"] as? String ?? "")
                return ["ok": true]
            case "move": Input.move(to: point)
            case "click": await Input.click(at: point, button: r["button"] as? String ?? "left", count: Int(number(r["count"], 1)))
            case "drag": await Input.drag(from: point, to: CGPoint(x: number(r["x2"]), y: number(r["y2"])))
            case "scroll": await Input.scroll(at: point, dx: number(r["dx"]), dy: number(r["dy"]))
            case "type": await Input.type(r["text"] as? String ?? "")
            case "press":
                guard Input.press(r["keys"] as? String ?? "") else { return ["ok": false, "error": "no such key: \(r["keys"] ?? "")"] }
            case "play":
                // Only into the app the request was made for.
                let front = NSWorkspace.shared.frontmostApplication
                guard let front, front.bundleIdentifier == r["app"] as? String else { return ["ok": false, "error": "the game is no longer in front"] }
                let steps = (r["steps"] as? [[String: Any]] ?? []).map { (key: $0["key"] as? String ?? "", at: number($0["at"]), ms: number($0["ms"], 100)) }
                guard Input.play(steps, in: front.processIdentifier, instead: r["instead"] as? Bool ?? false) else { return ["ok": false, "error": "no such key"] }
            case "release": Input.letGo()
            case "open": return try await Opener.open(r["what"] as? String ?? "")
            default: return ["ok": false, "error": "no such request"]
            }
            return ["ok": true]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    /// SoloCoder is in front when a request was typed there: typing would go into its own box.
    private func stepAside() async {
        guard let host, let app = NSRunningApplication(processIdentifier: host), !app.isHidden else { return }
        app.hide()
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == host {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

func number(_ value: Any?, _ other: Double = 0) -> Double { (value as? NSNumber)?.doubleValue ?? other }

/// The person's own hands. Any real use of the mouse or keyboard takes the computer back.
@MainActor
final class PersonWatch {
    private var tap: CFMachPort?
    private var on = false
    private var lastEscape = 0.0
    private var moved = 0.0
    private var movedSince = 0.0

    func start() {
        (on, moved, lastEscape) = (true, 0, 0)
        guard tap == nil else { return }
        let kinds: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel]
        let mask = kinds.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, me in
            if let me { MainActor.assumeIsolated { Unmanaged<PersonWatch>.fromOpaque(me).takeUnretainedValue().saw(type, event) } }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    func stop() { on = false }

    private func saw(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard on, event.getIntegerValueField(.eventSourceUserData) != Input.mark else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape {
                if now - lastEscape < 1 { return report("stop") }
                lastEscape = now
            } else { report("takeover") }
        case .mouseMoved, .leftMouseDragged:
            // A knock on the desk is not a decision.
            if now - movedSince > 0.5 { (moved, movedSince) = (0, now) }
            moved += hypot(event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY))
            if moved > 120 { report("takeover") }
        case .scrollWheel: break  // reading along
        default: report("takeover")
        }
    }

    private func report(_ what: String) {
        on = false
        Input.letGo()
        Hands.write(["event": what])
    }
}

/// Where it is about to act, for the person to see. Clicks pass through.
@MainActor
final class PointerRing {
    private var window: NSWindow?
    private let ring = CAShapeLayer()
    private let text = CATextLayer()
    private var fade: Task<Void, Never>?

    func show(at point: CGPoint, label: String) {
        let window = window ?? make()
        self.window = window
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        window.setFrameOrigin(CGPoint(x: point.x - 150, y: top - point.y - 40))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        text.string = label.isEmpty ? "" : "  \(label.prefix(40))  "
        text.isHidden = label.isEmpty
        let width = min(300, (text.string as? NSString)?.size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width ?? 0)
        text.frame = CGRect(x: 150 - width / 2, y: 2, width: width, height: 17)
        CATransaction.commit()
        window.alphaValue = 1
        window.orderFrontRegardless()
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        (pulse.fromValue, pulse.toValue, pulse.duration) = (1.7, 1, 0.16)
        ring.add(pulse, forKey: nil)
        fade?.cancel()
        fade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { self?.hide() }
        }
    }

    func hide() { window?.orderOut(nil) }

    private func make() -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = NSView(frame: window.contentLayoutRect)
        view.wantsLayer = true
        ring.frame = CGRect(x: 134, y: 24, width: 32, height: 32)
        ring.path = CGPath(ellipseIn: CGRect(x: 2, y: 2, width: 28, height: 28), transform: nil)
        ring.fillColor = NSColor.systemPurple.withAlphaComponent(0.18).cgColor
        ring.strokeColor = NSColor.systemPurple.cgColor
        ring.lineWidth = 3
        text.fontSize = 12
        text.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        text.backgroundColor = NSColor.systemPurple.cgColor
        text.foregroundColor = .white
        text.cornerRadius = 5
        text.alignmentMode = .center
        text.truncationMode = .end
        text.contentsScale = 2
        view.layer?.addSublayer(ring)
        view.layer?.addSublayer(text)
        window.contentView = view
        return window
    }
}
