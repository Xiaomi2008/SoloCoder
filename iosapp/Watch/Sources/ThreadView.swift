import SwiftUI

/// A chat, or a job on the Mac.
struct ThreadView: View {
    @StateObject private var model: PageModel
    @ObservedObject private var speaker = Speaker.shared
    @Environment(\.scenePhase) private var phase
    @State private var talking: Task<Void, Never>?

    init(place: WatchRequest.Place) { _model = StateObject(wrappedValue: PageModel(place)) }

    private var isJob: Bool { if case .job = model.place { true } else { false } }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let page = model.page { content(page) } else if model.problem == nil { ProgressView().frame(maxWidth: .infinity) }
                    if let problem = model.undone ?? model.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                }
                .padding(.horizontal, 4)
            }
            // An answer is read from its top too.
            .onChange(of: model.listening) { _, on in if on { withAnimation { scroll.scrollTo("talk", anchor: .bottom) } } }
            .onChange(of: model.heard) { scroll.scrollTo("talk", anchor: .bottom) }
            .onChange(of: model.page?.lines.last?.id) { _, id in if let id, model.page?.ask == nil { scroll.scrollTo(id, anchor: .top) } }
            // A question is read from its top.
            .onChange(of: model.page?.ask?.id) { _, id in if let id { withAnimation { scroll.scrollTo(id, anchor: .top) } } }
        }
        .navigationTitle(model.page?.title ?? "")
        .task(id: phase == .background) { if phase != .background { await model.follow() } }
        // With the wrist down an answer is still followed, and read when it is there.
        .onChange(of: phase) { _, now in if now == .background { talking?.cancel() } }
        .onDisappear { talking?.cancel(); speaker.stop() }
    }

    @ViewBuilder private func content(_ page: WatchPage) -> some View {
        if page.lines.isEmpty, page.working == nil { choices(page) }
        ForEach(page.lines) { line($0) }
        if let ask = page.ask { AskView(ask: ask, model: model).id(ask.id) }
        else if let working = page.working {
            HStack(spacing: 8) { ProgressView().frame(width: 20, height: 20); Text(working).font(.footnote).foregroundStyle(.secondary) }
        }
        if isJob, let note = page.macNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
        if model.listening { listening }
        else if model.acting { ProgressView().frame(maxWidth: .infinity) }
        else if page.ask == nil {
            // A chat takes the next word when it has answered; a job takes one at any time.
            if page.working == nil || isJob {
                let closed = isJob && (page.macNote != nil || page.folder.isEmpty)
                Button { talking = Task { await model.talk() } } label: {
                    Label("Talk", systemImage: "mic.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).disabled(closed)
                TextFieldLink(prompt: Text(isJob ? "Ask for something" : "Message")) {
                    Label("Type", systemImage: "keyboard").frame(maxWidth: .infinity)
                } onSubmit: { said in
                    let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    speaker.stop()
                    Task { await model.act(.send(text)) }
                }
                .buttonStyle(.bordered).disabled(closed)
            }
        }
        if page.working != nil, !model.acting, !model.listening {
            Button("Stop", systemImage: "stop.fill", role: .destructive) { Task { await model.act(.stop) } }.buttonStyle(.bordered)
        }
        if page.working == nil, !model.listening, let last = page.lines.last, last.kind == .answer {
            Button(speaker.text == nil ? "Read aloud" : "Stop reading", systemImage: speaker.text == nil ? "speaker.wave.2.fill" : "stop.fill") {
                if speaker.text == nil { speaker.say(last.text) } else { speaker.stop() }
            }
            .font(.footnote).buttonStyle(.bordered)
        }
    }

    private var listening: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.heard.isEmpty ? "Listening…" : model.heard, systemImage: "waveform")
                .symbolEffect(.variableColor.iterative).foregroundStyle(model.heard.isEmpty ? .secondary : .primary)
            HStack {
                Button("Cancel", systemImage: "xmark") { talking?.cancel() }.labelStyle(.iconOnly).buttonStyle(.bordered).fixedSize()
                Button { model.doneTalking() } label: { Label("Send", systemImage: "arrow.up").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).id("talk")
    }

    @ViewBuilder private func choices(_ page: WatchPage) -> some View {
        if isJob, page.folders.count > 0 { choice("Folder", page.folders, page.folder) { .folder($0) } }
        if page.models.count > 1 { choice("Model", page.models, page.model) { .model($0) } }
    }

    private func choice(_ title: String, _ all: [WatchPage.Choice], _ now: String, _ act: @escaping (String) -> WatchRequest.Act) -> some View {
        Picker(title, selection: Binding(get: { now }, set: { new in Task { await model.act(act(new)) } })) {
            ForEach(all) { Text($0.name).tag($0.id) }
        }
        .pickerStyle(.navigationLink)
    }

    @ViewBuilder private func line(_ line: WatchPage.Line) -> some View {
        switch line.kind {
        case .user:
            Text(line.text).padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.accent.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 16)
        case .answer: WatchMarkdown(source: line.text)
        case .step: Text(line.text).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(3)
        case .note: Text(line.text).font(.footnote).foregroundStyle(.secondary)
        case .problem: Text(line.text).font(.footnote).foregroundStyle(.orange)
        }
    }
}

/// The whole of what is asked: a yes covers what is on this card. The buttons come after it.
struct AskView: View {
    let ask: WatchPage.Ask
    @ObservedObject var model: PageModel
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(ask.title, systemImage: "hand.raised.fill").font(.headline).foregroundStyle(.orange)
            ForEach(Array(ask.parts.enumerated()), id: \.offset) { _, part in
                if !part.label.isEmpty { Text(part.label).font(.caption2).foregroundStyle(.secondary) }
                Text(part.text).font(ask.locked || !part.label.isEmpty ? .system(.caption, design: .monospaced) : .body)
            }
            if ask.tooLong { Text("It is too long for the watch. Read and approve it on your iPhone.").font(.footnote) }
            else {
                Button { answer(true) } label: { Label("Approve", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
            }
            Button { answer(false) } label: { Text("Refuse").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
        }
        .disabled(checking || model.acting)
    }

    private func answer(_ yes: Bool) {
        checking = true
        Task {
            defer { checking = false }
            if yes, ask.locked, !(await PhoneLink.isOwner(ask.title)) {
                model.undone = "Not approved. Set a passcode on the watch, or approve it on your iPhone."
                return
            }
            await model.act(.answer(id: ask.id, yes: yes))
        }
    }
}

/// What fits a watch of Markdown: a table becomes one line for each row.
struct WatchMarkdown: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Block.parse(source).enumerated()), id: \.offset) { _, block in view(block) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(_ block: Block) -> some View {
        switch block {
        case .text(let t): Text(Block.inline(t))
        case .heading(_, let t): Text(Block.inline(t)).font(.headline)
        case .item(let mark, let t, _):
            HStack(alignment: .firstTextBaseline, spacing: 5) { Text(mark).foregroundStyle(.secondary); Text(Block.inline(t)) }
        case .quote(let t): Text(Block.inline(t)).foregroundStyle(.secondary)
        case .code(_, let code): Text(code).font(.system(.caption2, design: .monospaced))
        case .rule: Divider()
        case .table(let rows, _):
            ForEach(Array(rows.dropFirst().enumerated()), id: \.offset) { _, row in
                Text(Block.inline(zip(rows[0], row).map { "\($0): \($1)" }.joined(separator: "\n"))).font(.footnote)
                Divider()
            }
        }
    }
}
