import AppKit
import Carbon.HIToolbox

/// The mouse and the keyboard. Every event carries a mark, so `PersonWatch` knows them from the person's.
@MainActor
enum Input {
    static let mark: Int64 = 0x5010C0DE
    private static let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = mark
        s?.localEventsSuppressionInterval = 0
        return s
    }()

    private static func post(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: mark)
        event?.post(tap: .cghidEventTap)
    }

    private static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    static func move(to point: CGPoint) {
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
    }

    static func click(at point: CGPoint, button: String, count: Int) async {
        let kinds: (CGEventType, CGEventType, CGMouseButton) = switch button {
        case "right": (.rightMouseDown, .rightMouseUp, .right)
        case "middle": (.otherMouseDown, .otherMouseUp, .center)
        default: (.leftMouseDown, .leftMouseUp, .left)
        }
        move(to: point)
        await pause(25)  // for what shows itself under the pointer
        for n in 1...max(1, min(count, 3)) {
            for kind in [kinds.0, kinds.1] {
                let event = CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: point, mouseButton: kinds.2)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                post(event)
                await pause(12)
            }
        }
    }

    static func drag(from a: CGPoint, to b: CGPoint) async {
        move(to: a)
        await pause(40)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left))
        await pause(60)
        for i in 1...20 {
            let t = Double(i) / 20
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left))
            await pause(12)
        }
        await pause(60)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left))
    }

    /// Down is positive, in points, a wheel's click at a time.
    static func scroll(at point: CGPoint, dx: Double, dy: Double) async {
        move(to: point)
        await pause(15)
        let steps = max(1, min(30, Int(max(abs(dx), abs(dy)) / 60)))
        for _ in 0..<steps {
            post(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-dy / Double(steps)), wheel2: Int32(-dx / Double(steps)), wheel3: 0))
            await pause(8)
        }
    }

    static func type(_ text: String) async {
        for c in text {
            if c == "\n" || c == "\r\n" { _ = press("return"); await pause(12); continue }
            if c == "\t" { _ = press("tab"); await pause(12); continue }
            let units = Array(String(c).utf16)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(event)
            }
            await pause(4)
        }
    }

    /// "cmd+shift+t". False for a key that does not exist.
    static func press(_ keys: String) -> Bool {
        var parts = keys.lowercased().split(separator: "+", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        if keys.hasSuffix("+") { parts.append("=") }  // cmd++ is what people call zooming in
        guard let last = parts.popLast(), let code = codes[last] else { return false }
        var flags: CGEventFlags = []
        for part in parts {
            switch part {
            case "cmd", "command", "meta", "win": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return false
            }
        }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = flags
            post(event)
        }
        return true
    }

    // MARK: Keys held down, for games

    /// Longer than this nobody holds a key by voice, and a lost "stop" ends here.
    static let longest = 10_000.0
    /// Each key that is down, and the press that holds it: an older press must not let go of a newer one's.
    private static var held: [Int: Int] = [:]
    private static var presses = 0
    private static var heldIn: pid_t?
    private static var guardian: Task<Void, Never>?

    /// Presses each key at its time and lets go after its length, all in milliseconds from now.
    /// Returns at once. Keys already down stay down unless they are named again.
    /// With `instead` they do not: the others go up, and one that goes on is not let go in between.
    static func play(_ steps: [(key: String, at: Double, ms: Double)], in app: pid_t, instead: Bool = false) -> Bool {
        let known = steps.compactMap { step in
            let shift = step.key.hasPrefix("shift+")  // the only pair a game here needs: the camera, on shift and an arrow
            return codes[shift ? String(step.key.dropFirst(6)) : step.key].map { (code: $0, shift: shift, at: max(0, step.at), ms: step.ms) }
        }
        guard known.count == steps.count, !steps.isEmpty else { return false }
        heldIn = app
        if instead {
            rounds += 1
            let going = Set(known.filter { $0.at == 0 }.map(\.code))
            for code in held.keys where !going.contains(code) { held[code] = nil; key(code, down: false) }
        }
        for step in known {
            presses += 1
            let press = presses
            let round = rounds
            Task { @MainActor in
                await pause(Int(min(step.at, 30_000)))
                guard round == rounds, inFront else { return }
                if held[step.code] != nil, !instead { key(step.code, down: false); await pause(35) }  // seen as let go, for a second jump
                guard round == rounds, inFront else { return }
                let going = held[step.code] != nil
                held[step.code] = press
                if !going || !instead { key(step.code, down: true, shift: step.shift) }
                await pause(Int(min(max(step.ms, 50), longest)))
                guard held[step.code] == press else { return }
                held[step.code] = nil
                key(step.code, down: false)
            }
        }
        if guardian == nil {
            guardian = Task { @MainActor in
                // Another app in front must not get the keys.
                while !Task.isCancelled {
                    await pause(50)
                    if !inFront { letGo() }
                }
            }
        }
        return true
    }

    private static var rounds = 0
    private static var inFront: Bool { heldIn != nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == heldIn }

    /// Everything up, and nothing more of what was planned.
    static func letGo() {
        rounds += 1
        guardian?.cancel()
        guardian = nil
        for code in held.keys { key(code, down: false) }
        held = [:]
    }

    private static func key(_ code: Int, down: Bool, shift: Bool = false) {
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
        event?.flags = shift ? .maskShift : []
        // To the game itself: when it has just lost the keyboard, the key still goes up there and not elsewhere.
        if !down, let heldIn, !inFront { event?.setIntegerValueField(.eventSourceUserData, value: mark); event?.postToPid(heldIn); return }
        post(event)
    }

    private static let codes: [String: Int] = {
        var map: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
            "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "-": kVK_ANSI_Minus, "minus": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "plus": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash,
            "`": kVK_ANSI_Grave, "grave": kVK_ANSI_Grave,
        ]
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K,
                       kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V,
                       kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
        for (i, code) in letters.enumerated() { map[String(UnicodeScalar(UInt8(97 + i)))] = code }
        for (i, code) in [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9].enumerated() { map[String(i)] = code }
        for (i, code) in [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12].enumerated() { map["f\(i + 1)"] = code }
        return map
    }()
}
