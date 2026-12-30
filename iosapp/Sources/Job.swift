import Foundation

/// One line of a job as the phone draws it.
struct Step: Identifiable, Equatable {
    enum Kind: Equatable { case user, thinking, text, tool(name: String, state: ToolState), note, problem }
    enum ToolState: Equatable { case running, done, failed }
    let id: String
    var kind: Kind
    var text: String
    /// A tool's output.
    var output = ""
    /// Sent from here with the words. The Mac does not send them back.
    var pictures: [Data] = []
}

/// A session on the Mac: what was saved, then the runs the phone is following.
struct Job {
    var steps: [Step] = []
    /// The last event seen of each run, so a reconnect asks for the ones after it.
    var seen: [String: Int] = [:]
    /// Pictures sent to a run that has not read them yet, by the message's id.
    var steered: [String: [Data]] = [:]
    private var made = 0

    private mutating func add(_ kind: Step.Kind, _ text: String, id: String? = nil) {
        made += 1
        steps.append(Step(id: id ?? "\(made)", kind: kind, text: text))
    }

    mutating func say(_ text: String, pictures: [Data] = []) {
        add(.user, text)
        steps[steps.count - 1].pictures = pictures
    }
    mutating func note(_ text: String) { add(.note, text) }

    /// The saved chat, as `session.load` sends it.
    init(messages: [JSON] = [], leftOut: Int = 0) {
        if leftOut > 0 { note("\(leftOut) earlier messages are not shown.") }
        for message in messages {
            let role = message["role"] as? String
            let blocks = message["content"] as? [JSON] ?? [["type": "text", "text": message["content"] as? String ?? ""]]
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    let text = block["text"] as? String ?? ""
                    if !text.isEmpty, role != "system" { add(role == "assistant" ? .text : .user, text) }
                case "image_url", "image": add(.note, "Picture")
                case "tool_use":
                    let name = block["name"] as? String ?? "tool"
                    add(.tool(name: name, state: .done), Job.summary(name, block["arguments"] as? JSON ?? [:]), id: block["id"] as? String)
                case "tool_result":
                    finish(block["tool_use_id"] as? String, block["content"] as? String ?? "", failed: block["is_error"] as? Bool ?? false)
                default: break
                }
            }
        }
    }

    mutating func apply(_ event: JSON) {
        guard let run = event["run_id"] as? String, let seq = event["seq"] as? Int, seq > seen[run] ?? 0 else { return }
        seen[run] = seq
        let text = { (key: String) in event[key] as? String ?? "" }
        switch text("type") {
        case "reasoning_delta": grow(.thinking, text("message_id") + "-thinking", text("delta"))
        case "message_delta": grow(.text, text("message_id"), text("delta"))
        case "message_completed":
            // The whole text, right even if some of its pieces were dropped.
            let id = text("message_id"), whole = text("output_text")
            if let i = steps.lastIndex(where: { $0.id == id }) { steps[i].text = whole } else if !whole.isEmpty { add(.text, whole, id: id) }
        case "message_failed": add(.problem, text("error"))
        case "tool_call_started":
            let name = text("tool_name")
            add(.tool(name: name, state: .running), Job.summary(name, event["arguments"] as? JSON ?? [:]), id: text("tool_call_id"))
        case "tool_call_completed": finish(text("tool_call_id"), text("result"), failed: false)
        case "tool_call_failed": finish(text("tool_call_id"), text("error"), failed: true)
        case "background_task_started": note("Still running in the background. SoloCoder will carry on when it finishes.")
        case "background_task_finished": finish(text("tool_call_id"), text("output"), failed: text("state") != "completed")
        case "steering_delivered":
            let pictures = steered.removeValue(forKey: text("steer_id")) ?? []
            if text("text").isEmpty, pictures.isEmpty { note("Picture") } else { say(text("text"), pictures: pictures) }
        case "permission_resolved":
            if event["granted"] as? Bool == false { note(text("reason").isEmpty ? "Refused" : "Refused: " + text("reason")) }
        case "context_compaction_started": note("Shortening the conversation to make room…")
        case "run_failed": stopTools(); add(.problem, text("error"))
        case "run_cancelled": stopTools(); note("Stopped")
        default: break
        }
    }

    private mutating func grow(_ kind: Step.Kind, _ id: String, _ delta: String) {
        if let i = steps.lastIndex(where: { $0.id == id }) { steps[i].text += delta } else { add(kind, delta, id: id) }
    }

    private mutating func finish(_ id: String?, _ output: String, failed: Bool) {
        guard let id, let i = steps.lastIndex(where: { $0.id == id }), case .tool(let name, _) = steps[i].kind else { return }
        // The file tools say so in words.
        steps[i].kind = .tool(name: name, state: failed || output.hasPrefix("Error") ? .failed : .done)
        steps[i].output = output
    }

    private mutating func stopTools() {
        for i in steps.indices { if case .tool(let name, .running) = steps[i].kind { steps[i].kind = .tool(name: name, state: .failed) } }
    }

    static func summary(_ name: String, _ arguments: JSON) -> String {
        for key in ["command", "path", "pattern", "url", "query", "message"] {
            if let value = arguments[key] as? String, !value.isEmpty { return visible(value) }
        }
        return ""
    }

    /// Text with nothing hidden in it: control, invisible and direction-changing
    /// characters are spelled out, as they can make a command read as another one.
    static func visible(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for c in text.unicodeScalars {
            let hidden = c != "\n" && c != "\t" && [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned]
                .contains(c.properties.generalCategory)
            if hidden { out.append(contentsOf: String(format: "⟨U+%04X⟩", c.value).unicodeScalars) } else { out.append(c) }
        }
        return String(out)
    }
}

/// An action waiting for a yes or no.
struct Ask: Identifiable, Equatable {
    struct Part: Equatable { var label: String, text: String }
    let id: String
    let run: String
    let tool: String
    let parts: [Part]
    /// Anything but a change to a file asks for Face ID as well.
    let needsFace: Bool
    /// Why approving the whole job would not cover this; nil when it would.
    let alwaysAsked: String?
    /// The Mac can approve a whole job; an older SoloCoder there cannot.
    let offersJob: Bool

    init?(_ json: JSON) {
        guard let id = json["request_id"] as? String, let run = json["run_id"] as? String, let tool = json["tool_name"] as? String else { return nil }
        (self.id, self.run, self.tool) = (id, run, tool)
        alwaysAsked = json["always_asked"] as? String
        offersJob = json["always_asked"] is NSNull
        needsFace = !["write", "edit", "notebook_edit"].contains(tool)
        let arguments = json["arguments"] as? JSON ?? [:]
        let first = ["command", "path", "message", "find", "replace", "content", "new_source"]
        let keys = first.filter { arguments[$0] != nil } + arguments.keys.filter { !first.contains($0) }.sorted()
        parts = keys.compactMap { key in
            let value = arguments[key]!
            if value is NSNull { return nil }
            let text = value as? String ?? (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
            return Part(label: Self.labels[key] ?? key.replacingOccurrences(of: "_", with: " "), text: Job.visible(text))
        }
    }

    private static let labels = ["command": "Command", "path": "File", "find": "Replace this", "replace": "With this", "content": "New contents",
                                 "message": "Message", "new_source": "New contents", "working_dir": "Runs in"]

    var title: String {
        switch tool {
        case "bash", "bash_background": "Run this command?"
        case "write": "Write this file?"
        case "edit", "notebook_edit": "Change this file?"
        case "git_commit": "Make this commit?"
        case "kill_shell": "Stop this process?"
        default: "Allow \(tool.replacingOccurrences(of: "_", with: " "))?"
        }
    }
}
