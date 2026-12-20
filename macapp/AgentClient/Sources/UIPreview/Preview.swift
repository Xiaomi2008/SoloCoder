import AgentAppCore
import AgentAppUI
import AgentClient
import AppKit
import SwiftUI

// A window on the views, with a transcript fed in by hand.
//
// The views are the only code no automated check reaches, and until now the only
// way to see them was to launch the app: spawn the service, connect, choose a
// working directory through a panel, and get a real model to produce an answer
// shaped like the one you are trying to render. That is a ten-minute round trip
// for a change to a row, and it cannot show the cases a model may not produce
// today — a failed tool, a refused permission, a 40-line result, a table.
//
// So this target builds the events those cases produce, feeds them through the
// real `AppModel` (the real state machine, the real delta buffer, the real
// `Transcript`), and opens the real `RootView` on the result. What is on screen
// is what the service's events say, not a drawing of it.
//
//   swift run ui-preview
//
// It spawns no service and needs no model. `solocoder` is the app; this is the
// screen.

private func event(_ fields: [String: JSONValue]) -> AgentEvent? {
    guard let data = try? JSONEncoder().encode(fields) else { return nil }
    return try? AgentEvent.decode(from: data)
}

private func object(_ fields: [String: JSONValue]) -> JSONValue { .object(fields) }

/// A turn whose command outlived it.
private func backgroundScript() -> [AgentEvent] {
    let run = JSONValue.string("run_background")
    let message = JSONValue.string("msg_background")
    let call = JSONValue.string("call_background")
    let command = object(["command": .string("swift test --parallel && ./scripts/package_check.sh")])
    return [
        ["type": .string("run_started"), "run_id": run],
        ["type": .string("message_started"), "run_id": run, "message_id": message],
        [
            "type": .string("tool_call_started"), "run_id": run, "message_id": message,
            "tool_call_id": call, "tool_name": .string("bash"), "arguments": command,
        ],
        [
            "type": .string("background_task_started"), "run_id": run, "session_id": .string("sess_preview"),
            "task_id": .string("bg_preview"), "tool_call_id": call, "tool_name": .string("bash"),
            "arguments": command,
        ],
        [
            "type": .string("message_completed"), "run_id": run, "message_id": message,
            "output_text": .string("The test suite is running in the background. I'll pick this up when it finishes."),
        ],
        [
            "type": .string("run_completed"), "run_id": run, "final_message_id": message,
            "result": object([
                "run_id": run, "final_message_id": message,
                "output_text": .string("The test suite is running in the background."),
                "stop_reason": .string("end_turn"),
            ]),
        ],
    ].compactMap(event)
}

/// The answer a coding agent writes: headings, prose with inline runs, a fenced
/// block and a shell one, both list kinds, a table, a quote, a rule.
private let answer = """
    I read the parser and found the bug. Two things were dropping text.

    ## Cause

    The fence reader returned early, so an **unterminated** fence lost its body,
    and the list reader wrote `items[i]` back through a `let`, which copies the
    whole string — see `Transcript.appendDelta`.

    ```swift
    private func readFence(_ lines: [String], from start: Int) -> (String, Int) {
        var body: [String] = []
        var index = start + 1
        while index < lines.count {
            // An unterminated fence is the common case, not the edge case.
            body.append(lines[index])
            index += 1
        }
        return (body.joined(separator: "\\n"), index)
    }
    ```

    ```bash
    # rebuild and run the checks
    swift build && swift run agent-checks | grep -c "passed"
    ```

    **The fix**

    1. keep the tail, not the head, for the thinking stream
    2. bound the string, not the idiom — the copy is the cost
    3. parse markdown once, on the finished line

    | file | lines | why |
    | --- | ---: | --- |
    | Markdown.swift | 240 | the block parser, and the rule that no input line is ever dropped |
    | Transcript.swift | 40 | the result is kept, not previewed |
    | RootView.swift | 1,208 | the composer, the sidebar, the model menu, the refusal that wore a modal, and the answer a run leaves behind |

    > The answer is uncapped: it is the product.
    """

private let toolOutput = (1...40).map { "  \($0). let line = lines[index]" }.joined(separator: "\n")

/// The events of a run that shows every row kind the views have.
///
/// `UI_PREVIEW_SHORT=1` stops after the answer, so a capture of a 600-point
/// window shows the top of the timeline — the thinking line and the start of the
/// answer — instead of only its tail.
private func script() -> [AgentEvent] {
    var events: [AgentEvent] = []
    var dropped: [String] = []

    func add(_ fields: [String: JSONValue]) {
        if let event = event(fields) {
            events.append(event)
        } else {
            // A malformed event here is invisible on screen: the row it should
            // produce is simply not there, and a spinner that never stops is the
            // only sign. Say what was dropped.
            dropped.append(fields["type"]?.stringValue ?? "?")
        }
    }

    add(["type": .string("run_started"), "run_id": .string("r1")])

    // The thinking, then the answer it produced.
    add([
        "type": .string("message_started"), "run_id": .string("r1"), "message_id": .string("m1"),
    ])
    for chunk in ["Looking at the parser first", " — the fence reader is the suspect", ". Two bugs."] {
        add([
            "type": .string("reasoning_delta"), "run_id": .string("r1"), "message_id": .string("m1"),
            "delta": .string(chunk),
        ])
    }
    add([
        "type": .string("message_completed"), "run_id": .string("r1"), "message_id": .string("m1"),
        "output_text": .string(answer),
    ])

    // A tool that worked, with output long enough to need the disclosure.
    add([
        "type": .string("tool_call_started"), "run_id": .string("r1"), "message_id": .string("m1"),
        "tool_call_id": .string("t1"), "tool_name": .string("read"),
        "arguments": object(["path": .string("/Users/dev/Parser.swift"), "limit": .int(40)]),
    ])
    add([
        "type": .string("tool_call_completed"), "run_id": .string("r1"), "message_id": .string("m1"),
        "tool_call_id": .string("t1"), "tool_name": .string("read"), "result": .string(toolOutput),
    ])

    // A permission asked, granted for the session — the row the sheet leaves.
    add([
        "type": .string("permission_requested"), "run_id": .string("r1"), "request_id": .string("p1"),
        "tool_name": .string("bash"), "reason": .string("exec: runs a shell command"),
        "arguments": object(["command": .string("swift run agent-checks")]),
    ])
    add([
        "type": .string("permission_resolved"), "run_id": .string("r1"), "request_id": .string("p1"),
        "granted": .bool(true), "scope": .string("session"),
        "reason": .string("approved by the user for this session"),
    ])

    // A tool that failed, a compaction, and a refusal that made no tool row.
    add([
        "type": .string("tool_call_started"), "run_id": .string("r1"), "message_id": .string("m1"),
        "tool_call_id": .string("t2"), "tool_name": .string("grep"),
        "arguments": object(["pattern": .string("readFence"), "path": .string(".")]),
    ])
    add([
        "type": .string("tool_call_failed"), "run_id": .string("r1"), "message_id": .string("m1"),
        "tool_call_id": .string("t2"), "tool_name": .string("grep"),
        "error": .string("grep: ./build: No such file or directory"),
    ])
    add([
        "type": .string("context_compaction_started"), "run_id": .string("r1"),
        "reason": .string("context exceeded the window"),
    ])
    add([
        "type": .string("context_compaction_completed"), "run_id": .string("r1"),
        "reason": .string("context exceeded the window"),
    ])
    add([
        "type": .string("permission_requested"), "run_id": .string("r1"), "request_id": .string("p2"),
        "tool_name": .string("write"), "reason": .string("write: replaces a file"),
        "arguments": object(["path": .string("/etc/hosts"), "content": .string("127.0.0.1 evil")]),
    ])
    add([
        "type": .string("permission_resolved"), "run_id": .string("r1"), "request_id": .string("p2"),
        "granted": .bool(false), "scope": .string("once"), "reason": .string("user refused"),
    ])

    // A prompt left unanswered, for the sheet preview. The sheet is the one view
    // the scripted stream cannot otherwise show: it is presented while a
    // `permission_requested` is pending, and every prompt this script makes it
    // also answers. So the prompt is made worth reading — a multi-line command
    // with a timeout, a 30-line file — and the stream stops there.
    // One prompt, left unanswered, for the sheet preview. The sheet is the one
    // view the scripted stream cannot otherwise show: it is presented while a
    // `permission_requested` is pending, and every prompt this script makes it
    // also answers. So the prompt is made worth reading — a multi-line command
    // with a timeout, a 30-line file — and the stream stops there.
    //
    // Exactly one, not both: `.sheet(item:)` presents the first pending request
    // and keeps its content, so a stream with two prompts shows the first one
    // and a preview of the `write` sheet would be a picture of the `bash` one.
    let sheet = ProcessInfo.processInfo.environment["UI_PREVIEW_SHEET"]
    switch sheet {
    case "write":
        add([
            "type": .string("permission_requested"), "run_id": .string("r1"), "request_id": .string("p4"),
            "tool_name": .string("write"), "reason": .string("write: modifies files in the session directory"),
            "arguments": object([
                "path": .string("/Users/dev/Projects/SoloCoder/scripts/release.sh"),
                "content": .string(
                    (1...30).map { "echo step \($0) — building the release" }.joined(separator: "\n")
                ),
            ]),
        ])
    case .some:
        add([
            "type": .string("permission_requested"), "run_id": .string("r1"), "request_id": .string("p3"),
            "tool_name": .string("bash"), "reason": .string("exec: runs arbitrary commands"),
            "arguments": object([
                "command": .string("set -euo pipefail\nrm -rf .build\nswift build -c release\nswift run agent-checks"),
                "timeout": .int(120),
                "working_dir": .string("/Users/dev/Projects/SoloCoder"),
            ]),
        ])
    case nil:
        break
    }

    // An event this client has never heard of, and the answer after it.
    add(["type": .string("quantum_leap"), "run_id": .string("r1"), "why": .string("forward compatibility")])
    add(["type": .string("message_started"), "run_id": .string("r1"), "message_id": .string("m2")])
    for chunk in ["Both fixes are in; ", "**235 checks pass**."] {
        add([
            "type": .string("message_delta"), "run_id": .string("r1"), "message_id": .string("m2"),
            "delta": .string(chunk),
        ])
    }
    add([
        "type": .string("message_stats"), "run_id": .string("r1"), "message_id": .string("m2"),
        "input_tokens": .int(12170), "output_tokens": .int(412), "cached_tokens": .int(11800),
        "prefill_tps": .double(812.5), "decode_tps": .double(41.2), "time_to_first_token": .double(0.46),
    ])
    add([
        "type": .string("message_completed"), "run_id": .string("r1"), "message_id": .string("m2"),
        "output_text": .string("Both fixes are in; **235 checks pass**."),
    ])
    add([
        "type": .string("run_completed"), "run_id": .string("r1"), "final_message_id": .string("m2"),
        "result": object([
            "run_id": .string("r1"), "final_message_id": .string("m2"),
            "output_text": .string("done"), "stop_reason": .string("end_turn"),
        ]),
    ])
    if !dropped.isEmpty, let data = "ui-preview: events dropped (malformed): \(dropped)\n".data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
    // The sheet preview stops at the prompt and leaves it pending, so the real
    // state machine presents the real sheet. No terminal event: a finished run
    // would clear `pendingPermission` and the sheet would never open.
    if let sheet = ProcessInfo.processInfo.environment["UI_PREVIEW_SHEET"] {
        let wanted = sheet == "write" ? "p4" : "p3"
        if let index = events.firstIndex(where: {
            if case .permissionRequested(let e) = $0 { return e.requestId == wanted }
            return false
        }) {
            return Array(events.prefix(index + 1))
        }
    }

    // `UI_PREVIEW_RUNNING=1` stops mid-run with the model thinking: the state
    // the streaming thinking window and the open timeline are drawn in.
    if ProcessInfo.processInfo.environment["UI_PREVIEW_RUNNING"] != nil {
        // Without the permission prompts: unresolved by a terminal event, the
        // state machine would present the sheet over the view being looked at.
        var running = Array(events.prefix { if case .messageStarted(let e) = $0 { return e.messageId != "m2" }; return true })
            .filter {
                switch $0 {
                case .permissionRequested, .permissionResolved: return false
                default: return true
                }
            }
        let thinking = (1...14).map { "Step \($0): checking whether the fence reader keeps the closing line, then the list reader." }
        running.append(contentsOf: [
            event(["type": .string("message_started"), "run_id": .string("r1"), "message_id": .string("m2")]),
        ].compactMap { $0 })
        for line in thinking {
            if let e = event([
                "type": .string("reasoning_delta"), "run_id": .string("r1"), "message_id": .string("m2"),
                "delta": .string(line + "\n"),
            ]) { running.append(e) }
        }
        return running
    }

    // Short mode stops after the answer, and keeps the terminal event: a preview
    // that ends mid-run shows "Streaming" and a Cancel button, which reads as a
    // hang and is not a thing anyone is looking for in a screenshot.
    let short = ProcessInfo.processInfo.environment["UI_PREVIEW_SHORT"] != nil
    guard short else { return events }
    var trimmed = Array(events.prefix(6))
    if let last = events.last, last.isTerminal { trimmed.append(last) }
    return trimmed
}

/// Forty rounds of thinking, a tool call and its output, then an answer.
private func liveScript() -> [AgentEvent] {
    var fields: [[String: JSONValue]] = [["type": .string("run_started"), "run_id": .string("r1")]]
    for round in 1...40 {
        let message = JSONValue.string("m\(round)")
        fields.append(["type": .string("message_started"), "run_id": .string("r1"), "message_id": message])
        for word in "Checking whether the fence reader keeps the closing line in round \(round).".split(separator: " ") {
            fields.append([
                "type": .string("reasoning_delta"), "run_id": .string("r1"), "message_id": message,
                "delta": .string(word + " "),
            ])
        }
        for word in "Round \(round): the closing fence is dropped when the reader sees a nested block, so the next check reads the list reader.".split(separator: " ") {
            fields.append([
                "type": .string("message_delta"), "run_id": .string("r1"), "message_id": message,
                "delta": .string(word + " "),
            ])
        }
        fields.append(["type": .string("message_completed"), "run_id": .string("r1"), "message_id": message])
        let call = JSONValue.string("t\(round)")
        fields.append([
            "type": .string("tool_call_started"), "run_id": .string("r1"), "message_id": message,
            "tool_call_id": call, "tool_name": .string("bash"),
            "arguments": object(["command": .string("swift run agent-checks --filter fence\(round)")]),
        ])
        fields.append([
            "type": .string("tool_call_completed"), "run_id": .string("r1"), "message_id": message,
            "tool_call_id": call, "tool_name": .string("bash"), "result": .string(toolOutput),
        ])
    }
    fields.append([
        "type": .string("message_completed"), "run_id": .string("r1"), "message_id": .string("m41"),
        "output_text": .string(answer),
    ])
    fields.append([
        "type": .string("run_completed"), "run_id": .string("r1"), "final_message_id": .string("m41"),
        "result": object([
            "run_id": .string("r1"), "final_message_id": .string("m41"),
            "output_text": .string("done"), "stop_reason": .string("end_turn"),
        ]),
    ])
    return fields.compactMap(event)
}

/// A long-horizon run, shaped like a real one: thinking far past the live
/// window, a structured note between tool calls (drawn by `AnswerText`, not
/// `MarkdownView`), and long tool output, arriving in small pieces.
private func heavyScript(rounds: Int = 60, tag: String = "") -> [AgentEvent] {
    let run = JSONValue.string("r\(tag)1")
    var fields: [[String: JSONValue]] = [["type": .string("run_started"), "run_id": run]]
    let thought = String(repeating: "The reader closes the fence only when the indent matches, so a nested block keeps it open. ", count: 40)
    for round in 1...rounds {
        let message = JSONValue.string("m\(tag)\(round)")
        fields.append(["type": .string("message_started"), "run_id": run, "message_id": message])
        var rest = Substring(thought)
        while !rest.isEmpty {
            fields.append([
                "type": .string("reasoning_delta"), "run_id": run, "message_id": message,
                "delta": .string(String(rest.prefix(40))),
            ])
            rest = rest.dropFirst(40)
        }
        let note = """
        ## Round \(round)

        What the last check showed:

        - the closing fence is dropped when the reader sees a nested block
        - the list reader keeps the indent of the item above it
        - **next:** run the fence checks with the nested case \(round)
        """
        var text = Substring(note)
        while !text.isEmpty {
            fields.append([
                "type": .string("message_delta"), "run_id": run, "message_id": message,
                "delta": .string(String(text.prefix(12))),
            ])
            text = text.dropFirst(12)
        }
        fields.append(["type": .string("message_completed"), "run_id": run, "message_id": message, "output_text": .string(note)])
        let call = JSONValue.string("t\(tag)\(round)")
        fields.append([
            "type": .string("tool_call_started"), "run_id": run, "message_id": message,
            "tool_call_id": call, "tool_name": .string("bash"),
            "arguments": object(["command": .string("swift run agent-checks --filter fence\(round)")]),
        ])
        fields.append([
            "type": .string("tool_call_completed"), "run_id": run, "message_id": message,
            "tool_call_id": call, "tool_name": .string("bash"),
            "result": .string(String(repeating: toolOutput + "\n", count: 6)),
        ])
    }
    fields.append([
        "type": .string("run_completed"), "run_id": run, "final_message_id": .string("m\(tag)\(rounds)"),
        "result": object([
            "run_id": run, "final_message_id": .string("m\(tag)\(rounds)"),
            "output_text": .string("done"), "stop_reason": .string("end_turn"),
        ]),
    ])
    return fields.compactMap(event)
}

/// A process launched from a shell starts `.prohibited`: no Dock tile, no menu
/// bar, a window behind everything. Same line the app needs.
final class PreviewDelegate: NSObject, NSApplicationDelegate {
    var workingPill: WorkingPill?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // `UI_PREVIEW_DARK=1` draws the window dark without switching the system.
        if ProcessInfo.processInfo.environment["UI_PREVIEW_DARK"] != nil {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            // Looked at by screenshot, so it leaves the keyboard where it is.
            let environment = ProcessInfo.processInfo.environment
            guard environment["UI_PREVIEW_BACKGROUND"] == nil, environment["UI_PREVIEW_MULTI"] == nil,
                environment["UI_PREVIEW_STEER"] == nil
            else { return }
            NSApp.windows.first { $0.isVisible && !$0.title.isEmpty }?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// The composer's starting text. `\n` in the value is a newline, because a shell
/// argument cannot carry one and the state worth looking at is a multi-line
/// prompt with Send disabled under it.
private var draftSeed: String {
    (ProcessInfo.processInfo.environment["UI_PREVIEW_DRAFT"] ?? "").replacingOccurrences(of: "\\n", with: "\n")
}

private func previewModel(_ provider: String, _ providerLabel: String, _ model: String) -> ModelRow? {
    let json = """
        {"model":"\(model)","provider":"\(provider)","provider_label":"\(providerLabel)","wire_api":"chat", \
        "auth_mode":"api_key","label":"","family":"other","is_local":false, \
        "caps":{"tools":true,"vision":false,"reasoning":true,"streaming":true,"json_mode":false, \
        "context_window":131072,"max_output_tokens":null,"probed":false}, \
        "cost":{"kind":"free","input_per_mtok":null,"output_per_mtok":null}}
        """
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try? decoder.decode(ModelRow.self, from: Data(json.utf8))
}

struct UIPreviewApp: App {
    @NSApplicationDelegateAdaptor(PreviewDelegate.self) private var delegate
    @StateObject private var model: AppModel = {
        let model = AppModel()
        model.connected = true
        model.status = "openagent 0.4 · protocol 1 (preview, no service)"
        // `UI_PREVIEW_NOSCOPE=1` leaves the scope unset, which is the state that
        // disables Send — and the state the composer now has words for.
        model.workingDir =
            ProcessInfo.processInfo.environment["UI_PREVIEW_NOSCOPE"] == nil
            ? "/Users/dev/Projects/SoloCoder" : ""
        model.modelPolicy = "local_first"
        // The model menu's submenus: a local server, the Gemini API, ChatGPT.
        model.modelRows = [
            ("lmstudio", "LM Studio", "qwen3.5-9b"), ("lmstudio", "LM Studio", "gemma-4-12b"),
            ("gemini", "Google Gemini API", "gemini-flash-latest"), ("gemini", "Google Gemini API", "gemini-pro-latest"),
            ("openai_oauth", "ChatGPT Plus / Pro (unofficial)", "gpt-6.1-sol"),
        ].compactMap { previewModel($0.0, $0.1, $0.2) }
        model.selectedModel = "gemini/gemini-flash-latest"
        // The sidebar's states, one per shape the row has to handle: a title
        // that has to truncate at the column's width, a file from before titles
        // that falls back to its id, a session the service cannot read, and the
        // relative time. `UI_PREVIEW_EMPTY=1` also leaves the timeline empty,
        // which is the state a fresh window opens in.
        let now = Date().timeIntervalSince1970
        model.sessions = [
            SessionRow(
                sessionId: "sess_49ae9e0102f8415691b745f6", path: "~/.openagent/sessions/a.json",
                updatedAt: now - 2_500, messageCount: 2,
                title: "Why the fence parser drops the closing backticks in a nested code block"
            ),
            SessionRow(
                sessionId: "sess_7c1f0b8d99a24e5f8b6d11aa", path: "~/.openagent/sessions/b.json",
                updatedAt: now - 90_000, messageCount: 14,
                title: "Add a dmg target"
            ),
            SessionRow(
                sessionId: "sess_7c1f0b8d99a24e5f8b6d11ab", path: "~/.openagent/sessions/d.json",
                updatedAt: now - 3_000_000, messageCount: 6
            ),
            SessionRow(
                sessionId: "sess_damaged", path: "~/.openagent/sessions/c.json",
                updatedAt: now - 4_000_000, messageCount: 0, error: "not valid JSON"
            ),
        ]
        if let pace = ProcessInfo.processInfo.environment["UI_PREVIEW_STREAM"] {
            // `UI_PREVIEW_STREAM=<ms between events>`: a long run arriving in
            // real time, so following the stream can be watched.
            // `UI_PREVIEW_HISTORY=<turns>`: finished turns before the run, so the
            // earlier part of the transcript is long and lazy, as a real session's is.
            for turn in 0..<(Int(ProcessInfo.processInfo.environment["UI_PREVIEW_HISTORY"] ?? "") ?? 0) {
                model.transcript.addUserMessage("Earlier request \(turn + 1): check the fence reader again.")
                model.transcript.beginRun(runId: "rh\(turn)_1")
                for event in heavyScript(rounds: 6, tag: "h\(turn)_") { model.transcript.apply(event) }
            }
            model.transcript.addUserMessage("Find and fix the bug in the fence parser.")
            model.transcript.beginRun(runId: "r1")
            // `UI_PREVIEW_HEAVY=1` streams the long-horizon run instead.
            let events = ProcessInfo.processInfo.environment["UI_PREVIEW_HEAVY"] != nil ? heavyScript() : liveScript()
            model.ingest(AsyncStream { continuation in
                Task {
                    for event in events {
                        continuation.yield(event)
                        try? await Task.sleep(for: .milliseconds(Int(pace) ?? 120))
                    }
                    continuation.finish()
                }
            })
        } else if ProcessInfo.processInfo.environment["UI_PREVIEW_EMPTY"] == nil {
            model.transcript.addUserMessage("Find and fix the bug in the fence parser.")
            model.ingest(AsyncStream { continuation in
                for event in script() { continuation.yield(event) }
                // `UI_PREVIEW_BROWSER=<file.jpg>` adds a frame of the agent's
                // browser, so the live view can be looked at without a run.
                if let path = ProcessInfo.processInfo.environment["UI_PREVIEW_BROWSER"],
                   let jpeg = FileManager.default.contents(atPath: path),
                   let frame = event([
                       "type": .string("browser_frame"), "run_id": .string("run_preview"),
                       "data": .string(jpeg.base64EncodedString()),
                       "url": .string("https://news.ycombinator.com/"), "title": .string("Hacker News"),
                       "width": .int(1280), "height": .int(800),
                   ]) {
                    continuation.yield(frame)
                }
                // `UI_PREVIEW_BACKGROUND=1` leaves a command running in the
                // background, with the bar it puts over the composer. The stream
                // stays open: its end means the service, and the task, are gone.
                if ProcessInfo.processInfo.environment["UI_PREVIEW_BACKGROUND"] != nil {
                    for item in backgroundScript() { continuation.yield(item) }
                    return
                }
                // The same for `UI_PREVIEW_MULTI`: its sessions are still working.
                if ProcessInfo.processInfo.environment["UI_PREVIEW_MULTI"] != nil { return }
                continuation.finish()
            })
        }
        // `UI_PREVIEW_MULTI=1` puts sessions in every state in the sidebar.
        if ProcessInfo.processInfo.environment["UI_PREVIEW_MULTI"] != nil {
            model.parkPreviewSession(title: "Refactor the session store", activity: .running)
            model.parkPreviewSession(title: "Install the new build", activity: .needsApproval)
            model.parkPreviewSession(title: "Run the whole test suite", activity: .inBackground(1))
            model.parkPreviewSession(title: "Why is the cache cold?", activity: .finished)
            model.parkPreviewSession(title: "Update the release notes", activity: .failed)
        }
        // `UI_PREVIEW_STEER=1` (with `UI_PREVIEW_RUNNING=1`): messages typed
        // during the run, waiting for the agent's next step.
        if ProcessInfo.processInfo.environment["UI_PREVIEW_STEER"] != nil {
            model.pendingSteers = [
                PendingSteer(text: "use the H3 node for the narration too", steerId: "steer_1"),
                PendingSteer(text: "and keep the 1080p output"),
            ]
        }
        // `UI_PREVIEW_PALETTE=1` opens the command palette on a scripted
        // transcript, so the overlay can be looked at without a keyboard.
        if ProcessInfo.processInfo.environment["UI_PREVIEW_PALETTE"] != nil {
            model.paletteOpen = true
        }
        return model
    }()

    var body: some Scene {
        WindowGroup("SoloCoder preview") {
            RootView(prompt: draftSeed)
                .environmentObject(model)
                .frame(minWidth: 780, idealWidth: 1240, minHeight: 560, idealHeight: 820)
                // Hide the preview mid-run (`UI_PREVIEW_RUNNING=1`) to see the pill.
                .task { if delegate.workingPill == nil { delegate.workingPill = WorkingPill(model: model) } }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Command Palette") { model.paletteOpen = true }
                    .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(after: .pasteboard) {
                Button("Paste Image") {
                    NotificationCenter.default.post(name: .solocoderPasteImage, object: nil)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }
            ZoomCommands()
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}
