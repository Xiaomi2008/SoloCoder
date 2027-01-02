import AppKit
import Carbon.HIToolbox

/// What is under a point and what the keyboard goes to: for the safety rules, not the model.
@MainActor
enum Finder {
    static func front() -> [String: Any] {
        guard let app = NSWorkspace.shared.frontmostApplication else { return [:] }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        let window: AXUIElement? = value(element, kAXFocusedWindowAttribute)
        return ["app": app.localizedName ?? "", "bundle": app.bundleIdentifier ?? "", "pid": app.processIdentifier,
                "title": window.flatMap { value($0, kAXTitleAttribute) as String? } ?? ""]
    }

    /// Running games built by NX2Apple, the newest first. Not NX2Apple itself.
    private static func running() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier?.range(of: "^org\\.nxnative\\.[0-9a-fA-F]{16}$", options: .regularExpression) != nil && $0.activationPolicy == .regular }
            .sorted { ($0.launchDate ?? .distantPast) > ($1.launchDate ?? .distantPast) }
    }

    static func games() -> [[String: Any]] {
        running().map { ["app": $0.localizedName ?? "", "bundle": $0.bundleIdentifier ?? "", "pid": $0.processIdentifier] }
    }

    /// Never starts it a second time: only a game that runs is brought forward.
    static func activate(_ pid: pid_t) async -> Bool {
        guard let app = running().first(where: { $0.processIdentifier == pid }) else { return false }
        if app.isHidden { app.unhide() }
        app.activate()
        for n in 0..<60 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
            // macOS lets an app in the background ask, and not insist.
            if n == 10 { AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    /// Open menus are windows of their own, at a level nothing else uses.
    static func menuIsOpen() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { $0[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)) }
    }

    static func focused() -> [String: Any] {
        let everything = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(everything, 0.25)
        var found = (value(everything, kAXFocusedUIElementAttribute) as AXUIElement?).map(describe) ?? [:]
        if IsSecureEventInputEnabled() { found["secure"] = true }
        return found
    }

    /// The control that would take a click there, and the window it is in.
    static func under(_ point: CGPoint) -> [String: Any] {
        let everything = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(everything, 0.25)
        var element: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(everything, Float(point.x), Float(point.y), &element) == .success, let element,
              AXUIElementGetPid(element, &pid) == .success, pid != getpid() else { return ["element": [:], "window": window(at: point)] }
        let app = NSRunningApplication(processIdentifier: pid)
        let window: AXUIElement? = value(element, kAXWindowAttribute)
        return ["element": describe(element),
                "window": ["pid": pid, "app": app?.localizedName ?? "", "bundle": app?.bundleIdentifier ?? "",
                           "title": window.flatMap { value($0, kAXTitleAttribute) as String? } ?? ""]]
    }

    /// The same for an app that does not answer: its window, from the list of what is drawn.
    private static func window(at point: CGPoint) -> [String: Any] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(), number(w[kCGWindowAlpha as String], 1) > 0.01,
                  let box = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }), box.contains(point) else { continue }
            // The Dock keeps a clear window over the whole screen.
            if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock", NSScreen.screens.contains(where: { $0.frame.size == box.size }) { continue }
            return ["pid": pid, "app": w[kCGWindowOwnerName as String] as? String ?? "", "title": w[kCGWindowName as String] as? String ?? "",
                    "bundle": NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""]
        }
        return [:]
    }

    private static func describe(_ element: AXUIElement) -> [String: Any] {
        let role: String = value(element, kAXRoleAttribute) ?? ""
        var names = own(element)
        // An icon or a word inside a button: the button has the name.
        var up = element, kind = role
        for _ in 0..<3 where !["AXButton", "AXMenuItem", "AXLink", "AXPopUpButton", "AXCheckBox"].contains(kind) {
            guard let parent: AXUIElement = value(up, kAXParentAttribute) else { break }
            up = parent
            let r: String = value(up, kAXRoleAttribute) ?? ""
            if ["AXButton", "AXMenuItem", "AXLink"].contains(r) { kind = r; names += own(up) }
        }
        let sub: String = value(element, kAXSubroleAttribute) ?? ""
        var found: [String: Any] = ["role": kind, "label": Array(NSOrderedSet(array: names)).compactMap { $0 as? String }.joined(separator: " / "),
                "secure": sub == kAXSecureTextFieldSubrole as String]
        // The words themselves, to tell one row from another. Not a field's: that is what the person wrote.
        if role == "AXStaticText", let words: String = value(element, kAXValueAttribute) { found["text"] = String(words.prefix(200)) }
        // A checkbox or a switch: whether it is on.
        if role == "AXCheckBox" || role == "AXSwitch", let state: NSNumber = value(element, kAXValueAttribute) { found["on"] = state.intValue != 0 }
        return found
    }

    private static func own(_ element: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { value(element, $0) as String? }
            .filter { !$0.isEmpty }.map { String($0.prefix(120)) }
    }

    private static func value<T>(_ element: AXUIElement, _ name: String) -> T? {
        var found: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success, let found else { return nil }
        if T.self == AXUIElement.self { return CFGetTypeID(found) == AXUIElementGetTypeID() ? (found as! T) : nil }
        return found as? T
    }
}

@MainActor
enum Opener {
    /// A web address, a folder by its usual name, or an app by the name a person uses for it.
    static func open(_ what: String) async throws -> [String: Any] {
        let what = what.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: what), let scheme = url.scheme?.lowercased(), what.contains(":") {
            guard ["http", "https", "mailto"].contains(scheme) else { return ["ok": false, "error": "only web and mail addresses can be opened"] }
            return ["ok": NSWorkspace.shared.open(url), "opened": what]
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = ["downloads": "Downloads", "下载": "Downloads", "documents": "Documents", "文稿": "Documents", "desktop": "Desktop", "桌面": "Desktop",
                       "pictures": "Pictures", "图片": "Pictures", "movies": "Movies", "music folder": "Music", "home": ""]
        if let folder = folders[what.lowercased()] {
            return ["ok": NSWorkspace.shared.open(home.appending(path: folder)), "opened": what]
        }
        guard let app = find(what) else { return ["ok": false, "error": "no app called \(what) on this Mac"] }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let running = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        for _ in 0..<60 where !running.isActive { try? await Task.sleep(for: .milliseconds(25)) }
        return ["ok": true, "opened": running.localizedName ?? what]
    }

    private static func find(_ name: String) -> URL? {
        let wanted = plain(name)
        let running = NSWorkspace.shared.runningApplications.first { $0.activationPolicy == .regular && plain($0.localizedName ?? "") == wanted }
        if let url = running?.bundleURL { return url }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var apps: [(name: String, url: URL)] = []
        for folder in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", home + "/Applications",
                       "/System/Cryptexes/App/System/Applications", "/System/Library/CoreServices"] {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let url = URL(filePath: folder).appending(path: file)
                apps.append((plain(String(file.dropLast(4))), url))
                apps.append((plain(FileManager.default.displayName(atPath: url.path)), url))
            }
        }
        // "Chrome" is "Google Chrome", when nothing else ends so.
        let ending = apps.filter { $0.name.hasSuffix(" " + wanted) || $0.name.hasPrefix(wanted + " ") }
        if let url = apps.first(where: { $0.name == wanted })?.url ?? (Set(ending.map(\.url)).count == 1 ? ending[0].url : nil) { return url }
        // Said aloud, "NX2Apple" is "NX two Apple".
        let heard = squeezed(wanted)
        return heard.count < 3 ? nil : apps.first { squeezed($0.name) == heard }?.url
    }

    private static func squeezed(_ name: String) -> String {
        let digits = ["one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10"]
        return name.split { !$0.isLetter && !$0.isNumber }.map { digits[String($0)] ?? String($0) }.joined()
    }

    private static func plain(_ name: String) -> String {
        var name = name.lowercased().trimmingCharacters(in: .whitespaces)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        return name
    }
}
