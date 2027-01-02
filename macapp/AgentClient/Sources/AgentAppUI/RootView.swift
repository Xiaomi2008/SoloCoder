import AgentAppCore
import AgentClient
import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The views, in a library.
//
// They used to live in the executable target, which made them unreachable: a
// SwiftPM executable's types cannot be imported, so nothing outside that target
// could put them on screen — not a check, not a preview, not a second app. The
// app's logic is in `AgentAppCore` for the same reason (see the package's
// header): a target nothing can import is a target nothing can exercise.
//
// So: the views are here, `AgentApp` is the `@main` that opens a window on them,
// and `ui-preview` opens a window on them with a transcript fed in by hand —
// which is how a change to a row gets looked at before it gets shipped.
//
// The layout is Bionic's: a sidebar of sessions, a header naming the session, a
// centred reading column of turns, and a composer that is a card with its
// controls inside it. The colours and the hairlines are in `Theme`.
//
// The rule the whole file keeps is the one the package exists for: **a view
// draws, and the core decides.** Every word a row shows — the verb of a tool
// call, the duration of a turn, whether a line is process or result — is
// computed in `AgentAppCore`, where `swift run agent-checks` can reach it. What
// is left here is geometry.

// MARK: - Root

public struct RootView: View {
    @EnvironmentObject var model: AppModel
    private let initialPrompt: String
    @State private var query = ""

    /// `prompt` seeds the composer, so a preview can show the field as the user
    /// left it: multi-line, with a reason under it, Send greyed out.
    public init(prompt: String = "") {
        initialPrompt = prompt
    }

    public var body: some View {
        NavigationSplitView {
            Sidebar(query: $query)
                .navigationSplitViewColumnWidth(min: 190, ideal: Theme.sidebarWidth, max: 320)
        } detail: {
            Detail(initialPrompt: initialPrompt)
        }
        .tint(Theme.accent)
        // `maxWidth` and `maxHeight` and not only the minimums: a frame with a
        // maximum and no minimum takes its child's ideal size when the window
        // proposes nothing, and the split view then lays out at 590 points and
        // sits in the top-left of a 1,240-point window. The window is the thing
        // that has to win.
        .frame(minWidth: 760, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
        .sheet(item: $model.promptToAnswer) { request in
            PermissionSheet(request: request)
        }
        // A refusal is drawn in the window, not in a modal. The system alert is
        // a card with a bold title and a blue button that blocks the composer,
        // and this app's refusals are routine: no working directory, an unknown
        // model, a run that cannot reach its model. Routine does not wear a
        // modal.
        .overlay(alignment: .top) {
            if let banner = model.banner {
                BannerCard(text: banner) { model.banner = nil }
                    .padding(.top, 12)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: model.banner)
        .overlay {
            if model.paletteOpen {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.10)
                        .ignoresSafeArea()
                        .onTapGesture { model.paletteOpen = false }
                    CommandPalette()
                }
            }
        }
        .animation(.easeOut(duration: 0.14), value: model.paletteOpen)
    }
}

/// ⌘K: the app's actions in one searchable place.
///
/// The palette is deliberately thin: it lists the same things the sidebar,
/// composer and header already do, so a user can reach them without hunting
/// through the window. It is not a second settings surface; it is a keyboard
/// route to the first one.
struct CommandPalette: View {
    @EnvironmentObject var model: AppModel
    /// SwiftUI's own Settings action, not an AppKit selector guess. It opens
    /// the scene the app declares, and it is the same route the ⌘, menu uses.
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    /// The row ↵ will run. It is an index into the *filtered* list, not into
    /// the command list, because the ranking changes on every keystroke and a
    /// selection that kept its old position would jump to a different command
    /// as the user types.
    @State private var selected = 0
    @FocusState private var focused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.faint)
                    TextField("Type a command…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .focused($focused)
                        .onSubmit { runSelected() }
                    Button {
                        model.paletteOpen = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                    }
                    .buttonStyle(.plain)
                    .help("Close")
                }
                .padding(12)
                Divider().overlay(Theme.hairline)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if filtered.isEmpty {
                            Text("No matching commands")
                                .font(.caption)
                                .foregroundStyle(Theme.faint)
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        ForEach(Array(filtered.enumerated()), id: \.offset) { index, item in
                            Button {
                                run(item)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Image(systemName: item.symbol)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(index == active ? Theme.accent : Theme.faint)
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.callout)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(item.detail)
                                            .font(.caption2)
                                            .foregroundStyle(Theme.muted)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    if index == active {
                                        Text("↵")
                                            .font(.caption2)
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    index == active
                                        ? Theme.accent.opacity(0.12)
                                        : Color.clear,
                                    in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .id(index)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 330)
                // A selection the scroll has moved past is a row the user is
                // not looking at, so the list follows the arrow keys.
                .onChange(of: selected) { _, row in
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(row, anchor: .center)
                    }
                }

                HStack {
                    Text("↑↓ move · ↵ runs · Esc closes")
                        .font(.caption2)
                        .foregroundStyle(Theme.faint)
                    Spacer()
                    Text("\(filtered.count) commands")
                        .font(.caption2)
                        .foregroundStyle(Theme.faint)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 560)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .hairline(Theme.radius, color: Theme.edge)
        .shadow(color: .black.opacity(0.16), radius: 24, y: 10)
        .padding(.top, 72)
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in selected = 0 }
        // Arrow keys belong to the list, not the field: the field is focused so
        // typing works, and `onKeyPress` intercepts the two keys the palette
        // owns before the field can move a caret through the query.
        .onKeyPress(.upArrow) {
            move(-1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            move(1)
            return .handled
        }
        .onExitCommand { model.paletteOpen = false }
    }

    /// The highlighted row, clamped: a list that shrank under a selection from
    /// a longer query must not point past its end.
    private var active: Int {
        guard !filtered.isEmpty else { return 0 }
        return min(max(selected, 0), filtered.count - 1)
    }

    private func move(_ delta: Int) {
        guard !filtered.isEmpty else { return }
        selected = min(max(active + delta, 0), filtered.count - 1)
    }

    private func runSelected() {
        guard filtered.indices.contains(active) else { return }
        run(filtered[active])
    }

    private func run(_ item: PaletteCommand) {
        model.paletteOpen = false
        item.action()
    }

    /// The commands the palette offers, ranked by the core's `CommandSearch`.
    ///
    /// The filter used to be "any command whose title or detail contains the
    /// query", in the command list's own order. So `model` put a table row
    /// above "Refresh models", and `settings` was reachable only by its full
    /// name. Ranking is a rule, and the rule is in `AgentAppCore`, where the
    /// check suite can say what it selects.
    private var filtered: [PaletteCommand] {
        let ranked = CommandSearch.rank(commands.map(\.label), query: query)
        return ranked.map { commands[$0] }
    }

    private var commands: [PaletteCommand] {
        var items: [PaletteCommand] = []

        items.append(PaletteCommand(
            title: "New session",
            detail: "Start with an empty timeline",
            symbol: "square.and.pencil"
        ) { model.newRun() })

        items.append(PaletteCommand(
            title: "Open Settings",
            detail: "Defaults, keys, and model servers",
            symbol: "gearshape"
        ) { openSettings() })

        items.append(PaletteCommand(
            title: "Choose working directory",
            detail: model.workingDir.isEmpty ? "required — the scope the agent works in" : model.workingDir,
            symbol: "folder"
        ) { chooseWorkingDir(model) })

        if !model.workingDir.isEmpty {
            items.append(PaletteCommand(
                title: "Reveal working directory",
                detail: "Open the scope in Finder",
                symbol: "finder"
            ) { revealWorkingDir(model) })
        }

        items.append(PaletteCommand(
            title: "Refresh models",
            detail: "\(model.modelRows.count) models in the table",
            symbol: "arrow.clockwise"
        ) { Task { await model.refreshModels() } })

        if model.transcript.state.isRunning {
            items.append(PaletteCommand(
                title: "Cancel run",
                detail: model.transcript.state.label,
                symbol: "stop.fill"
            ) { model.cancel() })
        }

        if let answer = model.transcript.finalText, !answer.isEmpty {
            items.append(PaletteCommand(
                title: "Copy last answer",
                detail: "\(answer.count) characters",
                symbol: "doc.on.doc"
            ) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(answer, forType: .string)
            })
        }

        if let sessionId = model.sessionId {
            items.append(PaletteCommand(
                title: "Copy session id",
                detail: sessionId,
                symbol: "number"
            ) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(sessionId, forType: .string)
            })
        }

        if model.banner != nil {
            items.append(PaletteCommand(
                title: "Dismiss message",
                detail: model.banner ?? "",
                symbol: "xmark.circle"
            ) { model.banner = nil })
        }

        for row in model.modelRows {
            items.append(PaletteCommand(
                title: "Use \(row.display)",
                detail: "\(row.provider) · \(row.wireApi)",
                symbol: "cube.box"
            ) { model.chooseModel(row.key) })
        }

        items.append(PaletteCommand(
            title: "Thinking: model default",
            detail: "Let the model decide — the slow path",
            symbol: "brain"
        ) { model.reasoningEffort = nil })

        for effort in model.availableEfforts {
            items.append(PaletteCommand(
                title: "Thinking: \(effort.label)",
                detail: effort == ReasoningEffort.none ? "off — answers fastest" : "reasoning effort \(effort.rawValue)",
                symbol: "brain"
            ) { model.reasoningEffort = effort })
        }

        for mode in PermissionMode.allCases {
            let label = switch mode {
            case .ask: "Ask"
            case .allowReadonly: "Read-only"
            case .allowAll: "Auto"
            }
            let detail = switch mode {
            case .ask: "prompt before every risky tool"
            case .allowReadonly: "run reads, refuse writes"
            case .allowAll: "auto-approve every risky tool — not OS-sandboxed yet"
            }
            items.append(PaletteCommand(
                title: "Tools: \(label)",
                detail: detail,
                symbol: "hand.raised"
            ) { model.permissionMode = mode })
        }

        for entry in model.sidebarEntries {
            items.append(PaletteCommand(
                title: "Resume \(SessionTitle.label(entry.row))",
                detail: entry.activity?.label ?? "\(entry.row.messageCount) messages",
                symbol: "clock.arrow.circlepath"
            ) { model.open(entry.id) })
        }

        return items
    }
}

private struct PaletteCommand {
    let title: String
    let detail: String
    let symbol: String
    let action: () -> Void

    var label: CommandLabel { CommandLabel(title: title, detail: detail) }
}

/// Show the scope the tools work in. The Settings window has the same action;
/// it is a free function here because both call sites need it.
@MainActor
func revealWorkingDir(_ model: AppModel) {
    guard !model.workingDir.isEmpty else { return }
    let url = URL(fileURLWithPath: model.workingDir)
    guard FileManager.default.fileExists(atPath: model.workingDir) else {
        model.banner = "that working directory no longer exists"
        return
    }
    NSWorkspace.shared.activateFileViewerSelecting([url])
}

/// A refusal, in the app's own language: a hairline-bordered card at the top of
/// the window, in the app's accent, that leaves the composer usable.
struct BannerCard: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 12))
                .foregroundStyle(Theme.warning)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button("Dismiss", action: dismiss)
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
        }
        .padding(12)
        .frame(maxWidth: Theme.columnWidth)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.edge, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 14, y: 4)
    }
}

/// Choose the scope the agent works in.
///
/// A free function, called from the sidebar's footer: the panel is AppKit's and
/// modal. It used to sit in the toolbar, which shares 900 points with the window
/// title, two pickers, a segmented control and a menu — the group overflowed
/// into the `>>` chevron, and a control hidden in an overflow menu is a control
/// the user does not know they have.
@MainActor
func chooseWorkingDir(_ model: AppModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Choose"
    panel.message = "The agent's tools work inside this directory."
    if panel.runModal() == .OK, let url = panel.url {
        model.workingDir = url.path
    }
}

// MARK: - Sidebar

/// The sessions, and the two things that are always true about the app: what it
/// is connected to, and what directory it works in.
struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @Binding var query: String
    @State private var deleteTarget: SessionRow?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                model.newRun()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.pencil")
                    Text("New session")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .help("Start a session with an empty timeline")

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.faint)
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.callout)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.top, 8)

            List {
                ForEach(filtered) { entry in
                    SessionRowView(entry: entry)
                        .contentShape(Rectangle())
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous)
                                .fill(model.visibleKey == entry.id ? Theme.accent.opacity(0.12) : Color.clear)
                        )
                        .listRowSeparator(.hidden)
                        .onTapGesture { model.open(entry.id) }
                        .contextMenu {
                            Button("Delete Session", role: .destructive) { deleteTarget = entry.row }
                                // The row you are watching writes itself: the run
                                // saves its session when it ends, so a delete
                                // now would be undone a second later. The server
                                // refuses the same thing (`session_busy`) for a
                                // run the app cannot see — one started on the CLI.
                                .disabled(!entry.isSaved || !model.canDelete(entry.id))
                        }
                }
                // An empty list of files reads as a broken sidebar, and an empty
                // search reads as a broken search — the two answers are different.
                if model.sidebarEntries.isEmpty {
                    Text("No sessions yet")
                        .font(.caption)
                        .foregroundStyle(Theme.faint)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 12)
                } else if filtered.isEmpty {
                    Text("Nothing matches “\(query)”")
                        .font(.caption)
                        .foregroundStyle(Theme.faint)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 12)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            // The platform's selection pill is system blue and cannot be tinted
            // from here, so the row background is drawn in the app's own violet.
            // The List still owns the scroll, row sizing and context menu.
            // The name in the question, not the id: the user is about to remove
            // the conversation they recognise, and a 28-character string is not
            // a thing they can check.
            .confirmationDialog(
                deleteTarget.map { "Delete \u{201c}\(SessionTitle.label($0))\u{201d}?" } ?? "Delete Session?",
                isPresented: deletePromptShown,
                titleVisibility: .visible
            ) {
                Button("Delete Session", role: .destructive) {
                    if let row = deleteTarget {
                        let gone = row.sessionId
                        deleteTarget = nil
                        Task { await model.delete(gone) }
                    }
                }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("The conversation is removed from disk. This cannot be undone.")
            }

            Footer(query: $query)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .task { await model.refreshSessions() }
    }

    /// The stored sessions, filtered by the search field. The rule is the core's
    /// (`SessionTitle.matches`), so the check suite can say what a row answers
    /// to; the view only applies it.
    private var filtered: [SidebarEntry] {
        model.sidebarEntries.filter { SessionTitle.matches($0.row, query: query) }
    }

    /// The binding the dialog wants.
    ///
    /// The state holds the *row*, not the id: the question names the session,
    /// and answering it needs the title the user just read.
    private var deletePromptShown: Binding<Bool> {
        Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }
}

/// A stored session.
///
/// `AgentClient.SessionRow` is the protocol's row; this is its row on screen, so
/// the two names stay apart — an unqualified `SessionRow` in this file would
/// otherwise mean the view and not the payload.
struct SessionRowView: View {
    let entry: SidebarEntry

    private var row: AgentClient.SessionRow { entry.row }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // The id is 28 characters and the sidebar is 232 points, so the row
            // is a truncation case, not a layout case: the VStack has to be
            // offered the row's width for the Text to be able to cut itself.
            VStack(alignment: .leading, spacing: 1) {
                Text(SessionTitle.label(row))
                    .font(.callout)
                    .lineLimit(1)
                    // The tail, not the middle: the name is a sentence, and the
                    // end of a sentence is where its point is. The id row below
                    // is the one that truncates in the middle, because a prefix
                    // of an id is still an id you can type.
                    .truncationMode(.tail)
                Text(entry.activity?.label ?? subtitle)
                    .font(.caption2)
                    .foregroundStyle(entry.activity == nil ? Theme.faint : activityColor)
                if row.title != nil, entry.isSaved {
                    // The id stays visible under the name: it is what `--session`
                    // takes, and a sidebar that hides it leaves the CLI user
                    // reading a title they cannot type anywhere.
                    Text(row.sessionId)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(Theme.faint.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(row.sessionId)
            activityMark
            if row.error != nil {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(Theme.warning)
                    .help(row.error ?? "")
            }
        }
        .padding(.vertical, 2)
    }

    private var activityColor: Color {
        switch entry.activity {
        case .needsApproval: Theme.warning
        case .failed: Theme.danger
        default: Theme.accent
        }
    }

    @ViewBuilder private var activityMark: some View {
        switch entry.activity {
        case .running:
            ProgressView().controlSize(.mini).tint(Theme.accent).scaleEffect(0.8).accessibilityLabel("Working")
        case .needsApproval:
            Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(Theme.warning)
                .accessibilityLabel("Needs approval")
        case .inBackground:
            Image(systemName: "clock.arrow.circlepath").font(.caption2).foregroundStyle(Theme.accent)
                .accessibilityLabel("Task in background")
        case .finished:
            Circle().fill(Theme.accent).frame(width: 7, height: 7).accessibilityLabel("Finished, not seen yet")
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(Theme.danger)
                .accessibilityLabel("Failed")
        case nil:
            EmptyView()
        }
    }

    private var subtitle: String {
        let when = Date(timeIntervalSince1970: row.updatedAt)
        let text = Self.relativeFormatter.localizedString(for: when, relativeTo: Date())
        return "\(text) · \(row.messageCount) msgs"
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}

/// The connection and the scope: the two facts about the app itself, kept where
/// they are always visible.
struct Footer: View {
    @EnvironmentObject var model: AppModel
    @Binding var query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(Theme.hairline)
            HStack(spacing: 6) {
                Circle()
                    .fill(model.connected ? Theme.success : Theme.warning)
                    .frame(width: 7, height: 7)
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                Spacer()
                Button {
                    Task { await model.refreshModels() }
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.muted)
                .help("Reload the models the service offers")
                .accessibilityLabel("Reload models")
            }
            Button {
                chooseWorkingDir(model)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder").font(.system(size: 10))
                    Text(model.workingDir.isEmpty ? "choose a working directory" : (model.workingDir as NSString).lastPathComponent)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.workingDir.isEmpty ? Theme.warning : Theme.muted)
            .help(
                model.workingDir.isEmpty
                    ? "required — the scope the agent works in"
                    : "the scope the agent works in — click to change it\n\(model.workingDir)"
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - Detail

struct Detail: View {
    @EnvironmentObject var model: AppModel
    let initialPrompt: String

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Header()
                // Its own scroll position and pin for each session.
                TranscriptColumn().id(model.visibleSlotID)
                ComposerCard(prompt: initialPrompt)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            BrowserPanelSlot(panel: model.browserPanel)
        }
        .background(ZoomInAlias())
        .background(Theme.canvas)
    }
}

/// The session's name, and what the app is doing right now.
struct Header: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if model.transcript.state.isRunning || model.busy {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(model.transcript.state.label)
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Theme.fill, in: Capsule())
                }
                Spacer()
                if let answer = model.transcript.finalText {
                    // The run's last answer, from anywhere in the timeline: the
                    // per-answer copy is the one being read, this is the one that
                    // was scrolled past to ask a follow-up.
                    CopyButton(text: answer, label: "the last answer")
                }
                HStack(spacing: 5) {
                    Image(systemName: "cube.box")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.faint)
                    Text(model.selectedModel.isEmpty ? "router" : model.selectedModel)
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Theme.fill, in: Capsule())
                .help("The model for the next run. \(model.modelPolicy)")
            }
            .padding(.horizontal, 14)
            .frame(height: 44)

            if let notice = model.notice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(Theme.warning)
                    Text(notice).font(.caption).foregroundStyle(Theme.muted).lineLimit(2)
                    Spacer()
                    Button("OK") { model.notice = nil }.controlSize(.mini)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Theme.fill)
            }
        }
        // Opaque, and above a hairline: the timeline scrolls under the header,
        // and a transparent header shows the answer's tops through the title.
        .background(Theme.canvas)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    /// The first prompt, on one line. A session is named by what it asked for;
    /// with no prompt yet, it is a new session.
    private var title: String {
        for line in model.transcript.lines where !line.automatic {
            if case .user(let text) = line.kind {
                let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
                return first.isEmpty ? "New session" : String(first.prefix(80))
            }
        }
        return "New session"
    }
}

// MARK: - Transcript

/// The turns, following the stream.
///
/// The old rule was "scroll when the line count changes", which is the wrong
/// signal twice over: a 2k-character answer is one line, so its 1,300 deltas
/// change no count and the view sat still while the answer ran off the bottom;
/// and it scrolled even when the user had scrolled up to read something, yanking
/// them back down mid-sentence.
///
/// So the signal is the **last line's value** — it changes when a line is
/// appended and when the text in it grows — and it is acted on only while the
/// view is pinned to the bottom.
///
/// **Nothing is lazy on macOS 15.** The last turn never was: it grows and
/// shrinks, and `LazyVStack` drew a blank window when a tall turn folded under
/// an offset at its bottom. The earlier turns were, and that broke following:
/// the scroll view placed them by estimated heights, and as a run streamed it
/// re-placed them and moved the offset about a thousand points up, over and
/// over. The view stopped following a few seconds into a run, and a user who
/// scrolled down was thrown back up before reaching the end. Measured with
/// `UI_PREVIEW_HISTORY` and `UI_DEBUG_SCROLL`: thirty earlier turns, jumps of
/// 1,025 points; drawn eagerly, none. An earlier turn is folded to its prompt
/// and answer, and `.equatable()` skips the ones that did not change, so a long
/// session stays cheap without the lazy stack. Before macOS 15 the layout is
/// as it was.
///
/// The pin is read from the scroll geometry (macOS 15): an offset that moves
/// with the content the same size is the user scrolling, and sets the pin to
/// "at the bottom or not"; content that changes size is the stream, followed
/// while pinned. Before macOS 15 there is no geometry to read, and the layout
/// stays as it was: all lazy, pinned by the last turn's `onAppear` /
/// `onDisappear`.
///
/// On macOS 15 the view follows by offset — the content's height less the
/// window's — through a `ScrollPosition`, read from the same geometry that
/// decides the pin.
struct TranscriptColumn: View {
    @EnvironmentObject var model: AppModel
    @State private var pinned = true
    /// Bumped to ask for the bottom; on macOS 15 `EdgeFollow` does the scroll.
    @State private var toBottom = 0
    @AppStorage(Zoom.key) private var zoom = 1.0

    private static let bottom = "transcript-bottom"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if model.transcript.turns.isEmpty {
                        ContentUnavailable(
                            title: "No run yet",
                            detail: model.workingDir.isEmpty
                                ? "Choose a working directory to give the agent a scope."
                                : "Ask for something below — the agent works inside the scope.",
                            scope: model.workingDir.isEmpty ? nil : model.workingDir,
                            actionTitle: model.workingDir.isEmpty ? "Choose working directory" : nil,
                            action: model.workingDir.isEmpty ? { chooseWorkingDir(model) } : nil
                        )
                    }
                    if #available(macOS 15, *) {
                        let turns = model.transcript.turns
                        VStack(alignment: .leading, spacing: 20) {
                            ForEach(turns.dropLast()) { turn in
                                turnView(turn)
                            }
                        }
                        if let last = turns.last {
                            turnView(last)
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(model.transcript.turns) { turn in
                                turnView(turn)
                                    .onAppear { if isLast(turn) { pinned = true } }
                                    .onDisappear { if isLast(turn) { pinned = false } }
                            }
                        }
                    }
                }
                .padding(.vertical, 18)
                // Text that names no font of its own — a paragraph of the
                // answer — is body text, at the zoom.
                .zoomFont(.body)
                .environment(\.zoom, zoom)
                // The column widens with its text, so a zoomed line keeps its
                // length in characters until the window runs out.
                .frame(maxWidth: Theme.columnWidth * zoom)
                // The column, centred: the window is wider than a paragraph.
                .frame(maxWidth: .infinity, alignment: .center)
                Color.clear.frame(height: 1).id(Self.bottom)
            }
            .modifier(FollowGeometry(pinned: $pinned, request: toBottom))
            .background(Theme.canvas)
            .overlay(alignment: .bottomTrailing) {
                if !pinned, !model.transcript.turns.isEmpty {
                    Button {
                        pinned = true
                        scrollToBottom(proxy)
                    } label: {
                        Image(systemName: "arrow.down")
                            .zoomFont(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .background(Theme.surfaceRaised, in: Circle())
                    .hairline(14, color: Theme.edge)
                    .padding(14)
                    .accessibilityLabel("Scroll to bottom")
                }
            }
            .onChange(of: model.transcript.lines.last) { _, after in
                guard let after else { return }
                // The user's own message is always worth scrolling to: they just
                // typed it, and a view left scrolled up would hide it.
                if case .user = after.kind, !after.automatic { pinned = true }
                guard pinned else { return }
                scrollToBottom(proxy)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if #available(macOS 15, *) {
            toBottom &+= 1
        } else {
            proxy.scrollTo(Self.bottom, anchor: .bottom)
        }
    }

    private func turnView(_ turn: Turn) -> some View {
        // `.equatable()` is the difference between re-running every visible
        // turn's body on every publish and re-running only the turns that changed.
        TurnView(turn: turn)
            .equatable()
            .id(turn.id)
    }

    private func isLast(_ turn: Turn) -> Bool {
        turn.id == model.transcript.turns.last?.id
    }
}

/// Where the transcript is scrolled, and how tall it is.
private struct ScrollState: Equatable {
    var offset: CGFloat
    var content: CGFloat
    var container: CGFloat

    var atBottom: Bool { offset + container >= content - 24 }
}

/// The pin, from the scroll geometry, and the stream followed while pinned.
///
/// The user's scroll sets the pin: at the bottom or not. While pinned, content
/// that changes size is followed down to the bottom edge.
private struct FollowGeometry: ViewModifier {
    @Binding var pinned: Bool
    let request: Int

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.modifier(EdgeFollow(pinned: $pinned, request: request))
        } else {
            content
        }
    }
}

@available(macOS 15, *)
private struct EdgeFollow: ViewModifier {
    @Binding var pinned: Bool
    let request: Int
    @State private var position = ScrollPosition()
    @State private var userScrolling = false
    @State private var last = ScrollState(offset: 0, content: 0, container: 0)

    private static let debug = ProcessInfo.processInfo.environment["UI_DEBUG_SCROLL"] != nil

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollPhaseChange { before, after in
                userScrolling = after != .idle && after != .animating
                // A fling that ends at the bottom pins; one that ends above unpins.
                if before != .idle, before != .animating, after == .idle { pinned = last.atBottom }
                if Self.debug { log("phase \(before) → \(after) pinned \(pinned)") }
            }
            .onScrollGeometryChange(for: ScrollState.self) { geometry in
                ScrollState(
                    offset: geometry.contentOffset.y,
                    content: geometry.contentSize.height,
                    container: geometry.containerSize.height
                )
            } action: { before, after in
                last = after
                if Self.debug {
                    log("scroll offset \(Int(before.offset))→\(Int(after.offset)) content \(Int(before.content))→\(Int(after.content)) atBottom \(after.atBottom) pinned \(pinned) user \(userScrolling)")
                }
                let resized = after.content != before.content || after.container != before.container
                if userScrolling || (!resized && after.offset != before.offset) {
                    // A trackpad or a dragged scroller has a phase; a mouse wheel
                    // has none, and is an offset that moved with nothing resized.
                    pinned = after.atBottom
                } else if pinned, !after.atBottom {
                    toBottom(after)
                }
            }
            .onChange(of: request) { _, _ in toBottom(last) }
    }

    /// By offset, not `scrollTo(edge:)`: asking for the edge the position
    /// already names is no change, and the view stayed at the top of a session
    /// until the user scrolled once.
    private func toBottom(_ state: ScrollState) {
        position.scrollTo(y: max(0, state.content - state.container))
    }

    private func log(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

/// One prompt, the steps that worked on it, and the answer it ended on.
struct TurnView: View {
    let turn: Turn

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let user = turn.user, case .user(let text) = user.kind {
                if user.automatic {
                    BackgroundNoticeLine(text: text)
                } else {
                    UserBubble(text: text, images: user.images)
                }
            }
            let steps = turn.steps
            if !steps.isEmpty {
                StepsSection(turn: turn, steps: steps)
            }
            ForEach(turn.result) { line in
                AnswerLine(line: line).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension TurnView: Equatable {}

/// What opens a turn nobody typed: a background task calling the agent back.
struct BackgroundNoticeLine: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "arrow.uturn.backward.circle")
            .zoomFont(.caption)
            .foregroundStyle(Theme.muted)
            .lineLimit(2)
    }
}

/// The process, as a timeline: "Worked for 2m 50s · 12 steps ›".
///
/// Open while the turn is running — a run that shows nothing for two minutes
/// reads as a hang — and collapsed once it finishes, because the result is what
/// the person came for and the process is what they scroll past on the way to
/// the next prompt. The default is `turn.running`, and a click overrides it for
/// good: `expanded ?? turn.running`.
///
/// The steps are in arrival order, prose between tool calls included, each on a
/// rail with an icon for what kind of step it was: the shape of a run (read,
/// read, search, edit, run tests) is legible before a single label is read.
struct StepsSection: View {
    let turn: Turn
    let steps: [TranscriptLine]

    @State private var expanded: Bool?

    private var open: Bool { expanded ?? turn.running }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) { expanded = !open }
            } label: {
                HStack(spacing: 7) {
                    if turn.running {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .zoomFont(.system(size: 12))
                            .foregroundStyle(Theme.faint)
                    }
                    Text(turn.activityLabel)
                        .zoomFont(.callout.weight(.medium))
                        .foregroundStyle(turn.running ? Color.primary : Theme.muted)
                    Text(stepCount)
                        .zoomFont(.caption)
                        .foregroundStyle(Theme.faint)
                    Image(systemName: "chevron.right")
                        .zoomFont(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.faint)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                // The durations are read once for the turn and handed to each row
                // as a value: a row that carried the dictionary would compare it
                // in its `.equatable()` on every publish.
                let durations = turn.durations
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(shownSteps) { line in
                        StepRow(line: line, reasoningDuration: durations[line.id]).equatable()
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 4)
                .background(alignment: .topLeading) {
                    // The rail: one hairline behind the markers, from the first
                    // to the last.
                    Rectangle()
                        .fill(Theme.edge)
                        .frame(width: 1)
                        .padding(.top, 18)
                        .padding(.bottom, 14)
                        .padding(.leading, StepRow.markerSize / 2)
                }
                .transition(.opacity)
            }
        }
    }

    /// The steps, less the empty "thinking…" placeholder while a thinking
    /// line is already streaming: two spinners saying the same thing.
    private var shownSteps: [TranscriptLine] {
        let thinking = steps.contains { if case .reasoning = $0.kind { return $0.streaming } else { return false } }
        guard thinking else { return steps }
        return steps.filter { if case .assistant(let text) = $0.kind { return !(text.isEmpty && $0.streaming) } else { return true } }
    }

    private var stepCount: String {
        let tools = steps.filter { if case .tool = $0.kind { return true } else { return false } }.count
        switch tools {
        case 0: return ""
        case 1: return "· 1 tool call"
        default: return "· \(tools) tool calls"
        }
    }
}

/// One step on the rail: a marker for what kind of step, then the step.
struct StepRow: View {
    let line: TranscriptLine
    let reasoningDuration: TimeInterval?

    static let markerSize: CGFloat = 20

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            marker
                .frame(width: Self.markerSize, height: Self.markerSize)
                .background(Theme.canvas, in: Circle())
                .overlay(Circle().strokeBorder(markerEdge, lineWidth: 1))
            LineView(line: line, reasoningDuration: reasoningDuration)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The first line of every row sits on the marker's centre.
                .padding(.top, 1)
        }
    }

    @ViewBuilder private var marker: some View {
        switch line.kind {
        case .tool(let row):
            switch row.state {
            case .running: ProgressView().controlSize(.mini).tint(Theme.accent).scaleEffect(0.8)
            case .background: symbol("clock.arrow.circlepath", Theme.accent)
            case .done: symbol(ToolDisplay.symbol(tool: row.name), Theme.muted)
            case .failed: symbol("xmark", Theme.danger, weight: .bold)
            }
        case .reasoning:
            symbol("brain", line.streaming ? Theme.accent : Theme.accent.opacity(0.7))
        case .assistant:
            if line.streaming && line.isResult == false {
                symbol("ellipsis", Theme.accent)
            } else {
                symbol("text.bubble", Theme.muted)
            }
        case .messageFailed: symbol("exclamationmark", Theme.danger, weight: .bold)
        case .permission(let outcome):
            symbol(outcome.granted ? "hand.raised" : "hand.raised.slash", outcome.granted ? Theme.success : Theme.danger)
        case .compaction: symbol("arrow.down.right.and.arrow.up.left", Theme.muted)
        case .note: symbol("info", Theme.faint)
        case .user: symbol("person", Theme.muted)
        }
    }

    private var markerEdge: Color {
        if case .tool(let row) = line.kind, case .failed = row.state { return Theme.danger.opacity(0.5) }
        if case .reasoning = line.kind { return Theme.accent.opacity(0.35) }
        return Theme.edge
    }

    private func symbol(_ name: String, _ color: Color, weight: Font.Weight = .medium) -> some View {
        Image(systemName: name)
            .zoomFont(.system(size: 9.5, weight: weight))
            .foregroundStyle(color)
    }
}

extension StepRow: Equatable {}

/// The prompt, as the user's own words: on the right, on a surface, in a bubble.
struct UserBubble: View {
    let text: String
    var images: [TranscriptImage] = []

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(images) { image in
                        SentImage(image: image)
                    }
                }
                .frame(maxWidth: 560, alignment: .trailing)
            }
            Text(text)
                .zoomFont(.body)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 560, alignment: .trailing)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                .hairline(Theme.radius, color: Theme.accent.opacity(0.18))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// An image the prompt carried, as a thumbnail; a click shows it whole.
///
/// The bubble is what the user reads to know what the model was shown, so the
/// thumbnail is the image itself and not a chip that says "1 image".
struct SentImage: View {
    let image: TranscriptImage
    @State private var expanded = false

    var body: some View {
        if let nsImage = NSImage(data: image.data) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 220, maxHeight: 160)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
                .hairline(Theme.radiusSmall, color: Theme.edge)
                .onTapGesture { expanded = true }
                .help("Show the full image")
                .accessibilityLabel("Attached image")
                .accessibilityAddTraits(.isButton)
                .popover(isPresented: $expanded) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            maxWidth: min(nsImage.size.width, 900),
                            maxHeight: min(nsImage.size.height, 700)
                        )
                        .padding(8)
                }
        }
    }
}

/// The result of a turn: an answer, or a failure.
struct AnswerLine: View {
    let line: TranscriptLine

    var body: some View {
        switch line.kind {
        case .assistant(let text):
            AssistantLine(text: text, streaming: line.streaming, shown: line.shownBlocks)
        case .messageFailed(let error):
            FailedLine(error: error)
        default:
            EmptyView()
        }
    }
}

extension AnswerLine: Equatable {}

/// The assistant text, split by how far along it is.
///
/// An empty message is "thinking…" while it streams (and nothing once finished); a streaming one is the markdown it has
/// finished plus the block it is still writing; a finished one is markdown,
/// selectable, parsed once.
///
/// The streaming case draws `blocks` and `tail`, both handed over by the
/// transcript, and parses nothing: the reducer parsed the finished prefix at its
/// own pace and says where it stopped. That is what keeps the trap the thinking
/// line proved: a selectable `Text` rebuilds its text-kit view on every
/// character, and the model streams ~1.5 characters per chunk, so a 2k-character
/// answer is 1300 publishes; parsing the whole answer on each of them is O(n²) per
/// run. So the finished prefix is structure, parsed at its own pace, and the tail
/// — the block in progress, whose next character can turn `- it` into a rule — is
/// plain text until its blank line arrives.
///
/// The split is not asked for here. It was `Markdown.split(text).tail`, O(n) in
/// the answer on every publish, and it recomputed the boundary: with the reducer
/// scanning on a gate, its `blocks` stop at the oldest blank line and a fresh
/// split's tail starts after the newest, so the text between them was drawn by
/// neither and disappeared while the answer streamed.
///
/// The bound is not applied here. It is `TranscriptLine.shownBlocks`, which the
/// core computes: "at most 60 blocks, each at most 2000 characters, the last
/// 2000 characters of the tail, and here is what that left out" is a fact a check
/// can assert, and a view cannot.
///
/// A finished answer is bounded by the same rule, and the rest of it is one
/// button away. That is not a compromise about where to put a scrollbar: the row
/// is in the viewport, so its blocks are laid out on every publish, and a
/// 20,000-character answer is 2,573 of them. The live app spent 90 seconds at
/// 100% CPU and 800 MB doing exactly that, and would not take the Stop click.
/// Reading an answer means the end of it; the beginning is what "Show all" is
/// for, and that is a choice the user makes with a name on it.
struct AssistantLine: View {
    let text: String
    let streaming: Bool
    var shown: ShownBlocks = ShownBlocks()

    /// Per row, because two answers in one turn are read differently: the last
    /// one is the result, the one before it is a step.
    @State private var expanded = false

    /// The answer, as markdown, is the thing worth taking away. A run writes
    /// several answers around its tool calls, so the copy is per line — "the
    /// answer" here means the one being looked at. Not while streaming: the text
    /// is not finished, and a copy of a half-arrived answer is a half answer in
    /// the pasteboard. The copy is the whole answer even when the row is not,
    /// because the bound is about what the screen lays out, not about what the
    /// run said.
    @ViewBuilder private var copy: some View {
        CopyButton(text: text, label: "this answer").padding(4)
    }

    var body: some View {
        if text.isEmpty {
            // Only while it streams: a finished message with no text (a turn that was only tool calls) is
            // not thinking, and a spinner on it outlives the run.
            if streaming {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("thinking…").foregroundStyle(Theme.muted)
                }
            }
        } else if streaming {
            VStack(alignment: .leading, spacing: 8) {
                if !shown.hiddenSummary.isEmpty {
                    Text("… \(shown.hiddenSummary) above are not shown")
                        .zoomFont(.caption).foregroundStyle(Theme.muted)
                }
                BlocksView(blocks: shown.shown)
                if shown.cutChars > 0 {
                    Text("… \(shown.cutChars) characters of this answer are not shown")
                        .zoomFont(.caption).foregroundStyle(Theme.muted)
                }
                if !shown.tail.isEmpty {
                    Text(shown.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if expanded || shown.isEmpty {
            // `shown` is empty when the answer has no structure to bound — a
            // paragraph, a code block — and drawing it whole is the whole answer
            // in a handful of views.
            VStack(alignment: .leading, spacing: 8) {
                MarkdownView(text: text)
                if expanded {
                    Button("Show less") { expanded = false }
                        .zoomFont(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.muted)
                }
            }
            .overlay(alignment: .topTrailing) { copy }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if !shown.hiddenSummary.isEmpty {
                    Text("… \(shown.hiddenSummary) above are not shown")
                        .zoomFont(.caption).foregroundStyle(Theme.muted)
                }
                AnswerText(blocks: shown.shown)
                if shown.cutChars > 0 {
                    Text("… \(shown.cutChars) characters of this answer are not shown")
                        .zoomFont(.caption).foregroundStyle(Theme.muted)
                }
                if !shown.tail.isEmpty {
                    Text(shown.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !shown.revealLabel.isEmpty {
                    Button(shown.revealLabel) { expanded = true }
                        .zoomFont(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                }
            }
            .textSelection(.enabled)
            .overlay(alignment: .topTrailing) { copy }
        }
    }
}

/// A line of the process, inside the turn's disclosure.
struct LineView: View {
    let line: TranscriptLine
    /// The thinking's duration, from the turn's one pass over its lines.
    let reasoningDuration: TimeInterval?

    // `body` must be declared here, not in an extension: Swift applies the
    // result-builder transform to a `body` in the type's own declaration and
    // not to one in an extension, so a `switch` body in an extension fails with
    // "branches have mismatching types" for branches that are all Views.

    var body: some View {
        // One struct per row kind. A single switch with inline bodies is one
        // enormous result-builder expression, and the type checker gives up on
        // it ("branches have mismatching types", for branches that are all
        // Views). It is also the unit SwiftUI diffs: a row whose TranscriptLine
        // did not change is skipped only if the row is a view of its own.
        switch line.kind {
        case .user(let text):
            // A prompt is never activity, so this branch is unreachable; it is
            // here so the switch is total and stays total when a kind is added.
            UserBubble(text: text, images: line.images)
        case .assistant(let text):
            AssistantLine(text: text, streaming: line.streaming, shown: line.shownBlocks)
        case .reasoning(let text):
            ReasoningLine(text: text, streaming: line.streaming, duration: reasoningDuration)
        case .messageFailed(let error):
            FailedLine(error: error)
        case .tool(let row):
            ToolLine(row: row)
        case .permission(let outcome):
            PermissionLine(outcome: outcome)
        case .compaction(let row):
            CompactionLine(row: row)
        case .note(let text):
            NoteLine(text: text)
        }
    }
}

/// `ForEach` can then skip a line whose `TranscriptLine` did not change,
/// instead of re-running every visible line's body on every publish.
extension LineView: Equatable {}

/// The model thinking out loud, as progress.
///
/// Open while it streams — ten seconds of a spinner that has not moved reads as
/// a hang, and this is the ten seconds. Collapsed once the answer starts, so it
/// does not push the reply off screen. Subdued because it is not the answer:
/// the model never sees it again, and the user is not reading a result.
struct ReasoningLine: View {
    let text: String
    let streaming: Bool
    /// How long it ran, from the turn's stamps. A history loaded from disk
    /// answers 0, which is the "Reasoned" label with the number left out.
    var duration: TimeInterval? = nil

    @State private var expanded: Bool?

    private var open: Bool { expanded ?? streaming }

    /// How much of the thinking the streaming view lays out.
    ///
    /// A `Text` lays out its whole string on every publish, so a streaming `Text`
    /// of the entire accumulated thinking costs O(n) per update and O(n²) per
    /// run: at 480k characters the app re-lays-out a novella sixteen times a
    /// second. That is the second reason a run crawls while the model thinks —
    /// the first is the per-delta publish in `AppModel`, the third is the
    /// per-delta string copy in `Transcript`.
    ///
    /// The user is watching the model work, not reading the first 400k characters
    /// of its thinking, so the streaming view shows the tail: the part that is
    /// arriving. The finished view is collapsed and rendered once, so it shows
    /// everything the transcript kept — which is itself a tail, bounded at
    /// `Transcript.reasoningKeep`.
    private static let streamingWindow = 1_200

    private var shown: String {
        // `utf8.count` is O(1); `text.count` walks the string, which is the cost
        // this window exists to avoid.
        guard streaming, text.utf8.count > Self.streamingWindow else { return text }
        return "… " + String(text.suffix(Self.streamingWindow))
    }

    /// Not selectable while it streams: a selectable `Text` rebuilds its
    /// text-kit view on every character. A ternary cannot express this —
    /// `.enabled` and `.disabled` are different types.
    @ViewBuilder
    private var reasoningText: some View {
        if streaming {
            // The live tail, in a short window anchored to its bottom: the
            // newest line is always the one in view, and the top fades out so
            // the thinking reads as passing by, not as a wall above the answer.
            Text(shown)
                .zoomFont(.callout)
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Its full height, then clipped from the top: a `Text` offered
                // less height truncates its *end*, which is the newest line.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: Self.liveHeight, alignment: .bottom)
                .clipped()
                .mask(
                    LinearGradient(
                        stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.35)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
        } else {
            Text(text)
                .zoomFont(.callout)
                .foregroundStyle(Theme.muted)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// About five lines of callout: enough to watch the model work, too little
    /// to push the answer off the screen.
    private static let liveHeight: CGFloat = 92

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { expanded = !open }
            } label: {
                HStack(spacing: 5) {
                    Text(label)
                        .zoomFont(.callout)
                        .foregroundStyle(streaming ? Theme.accent : Theme.muted)
                    if !streaming {
                        Image(systemName: "chevron.right")
                            .zoomFont(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.faint)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                reasoningText
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Theme.accent.opacity(0.3))
                            .frame(width: 2)
                    }
            }
        }
    }

    /// "Thought for 12s", "Thinking…" while it goes, and "Thought" for a
    /// history whose lines all arrived at one instant.
    private var label: String {
        if streaming { return "Thinking…" }
        guard let text = DurationFormat.short(duration) else { return "Thought" }
        return "Thought for \(text)"
    }
}

struct FailedLine: View {
    let error: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .zoomFont(.caption)
                .foregroundStyle(Theme.danger)
            Text(error)
                .zoomFont(.callout)
                .foregroundStyle(Theme.danger)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
        .hairline(Theme.radiusSmall, color: Theme.edge)
    }
}

struct CompactionLine: View {
    let row: CompactionRow

    var body: some View {
        HStack(spacing: 6) {
            if case .done = row.state, let outcome = row.outcome {
                Text("context compacted — \(outcome)")
            } else {
                Text("compacting context — \(row.reason)")
            }
            switch row.state {
            case .running: ProgressView().controlSize(.small)
            case .done: if row.outcome == nil { Text("done").foregroundStyle(Theme.muted) }
            case .failed(let error): Text("failed: \(error)").foregroundStyle(Theme.danger)
            }
        }
        .zoomFont(.caption)
        .foregroundStyle(Theme.muted)
        .textSelection(.enabled)
    }
}

struct NoteLine: View {
    let text: String

    var body: some View {
        Text(text)
            .zoomFont(.caption)
            .foregroundStyle(Theme.faint)
            .textSelection(.enabled)
    }
}

/// A tool call: a verb, its object, and how long it took.
///
/// The row used to show the tool's name and a folded preview of its result —
/// `read  1. let line = lines[index] ⏎ 2. let line = …` — which named the
/// operation and then spent the line on the output the disclosure shows again.
/// The label is now the core's (`ToolDisplay.summary`): `Read Parser.swift`,
/// `Running npm test`. The result is only ever in the disclosure, which is where
/// the user opens the row to look.
struct ToolLine: View {
    @Environment(\.zoom) private var zoom
    let row: ToolCallRow

    @State private var expanded = false

    private var running: Bool { row.state == .running || row.state == .background }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    label
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if row.state == .background {
                        Text("in background")
                            .zoomFont(.caption)
                            .foregroundStyle(Theme.faint)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .zoomFont(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.faint)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .opacity(expanded ? 1 : 0.6)
                    Spacer(minLength: 8)
                    elapsed
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                details
            }
            if case .failed(let error) = row.state, !expanded {
                // A failure is worth its first line without a click.
                Text(error.split(whereSeparator: \.isNewline).first.map(String.init) ?? error)
                    .zoomFont(.system(.caption, design: .monospaced))
                    .foregroundStyle(Theme.danger)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
    }

    /// "Read" in the primary weight, "Parser.swift" after it: the verb says
    /// what happened, the object is what to scan for.
    private var label: Text {
        let summary = ToolDisplay.summary(tool: row.name, arguments: row.arguments, running: running)
        let parts = summary.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = Text(parts.first ?? summary)
            .font(ZoomFont.callout.weight(.medium).font(at: zoom))
            .foregroundColor(failed ? Theme.danger : .primary)
        guard parts.count > 1 else { return verb }
        return verb + Text(" " + parts[1]).font(ZoomFont.callout.font(at: zoom)).foregroundColor(Theme.muted)
    }

    private var failed: Bool {
        if case .failed = row.state { return true }
        return false
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            ArgumentSections(sections: ToolDisplay.sections(tool: row.name, arguments: row.arguments))

            // The output. The row used to store only a 240-character
            // one-liner, so expanding it showed the arguments and never what
            // the tool returned — the half the user opens the row for.
            if case .done(let text) = row.state, !text.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Result").zoomFont(.caption2.weight(.semibold)).foregroundStyle(Theme.faint)
                        Spacer()
                        CopyButton(text: text, label: "this result")
                    }
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(text)
                            .zoomFont(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 240)
                }
            }

            if case .failed(let error) = row.state {
                Text(error)
                    .zoomFont(.system(.caption, design: .monospaced))
                    .foregroundStyle(Theme.danger)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
        .hairline(Theme.radiusSmall)
    }

    /// The call's own clock, ticking once a second while it runs.
    ///
    /// `TimelineView` and not a timer in the model: the transcript's stamps are
    /// the record, and a live count is a view's business — it is the one piece of
    /// the screen that changes with no event, and it must not cost a publish.
    @ViewBuilder private var elapsed: some View {
        if running {
            TimelineView(.periodic(from: row.startedAt, by: 1)) { context in
                Text(DurationFormat.short(context.date.timeIntervalSince(row.startedAt)) ?? "…")
                    .zoomFont(.caption)
                    .foregroundStyle(Theme.faint)
                    .monospacedDigit()
            }
        } else if let text = DurationFormat.short(row.elapsed) {
            Text(text)
                .zoomFont(.caption)
                .foregroundStyle(Theme.faint)
                .monospacedDigit()
        }
    }
}

/// The commands still running after their turn ended, each with its clock and
/// a way to stop it. The prompt field below stays free while they run.
/// Messages sent during the run, until the agent takes them in.
struct PendingSteersBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.pendingSteers) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.refused ? "arrow.uturn.down" : "text.bubble")
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                    Text(item.text.isEmpty ? "\(item.images.count) image(s)" : item.text)
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Text(item.refused ? "sends when this run ends" : "at the agent's next step")
                        .font(.caption)
                        .foregroundStyle(Theme.faint)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
    }
}

struct BackgroundTasksBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.backgroundTasks) { task in
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                    Text(ToolDisplay.summary(tool: task.toolName, arguments: task.arguments, running: true))
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    TimelineView(.periodic(from: task.startedAt, by: 1)) { context in
                        Text(DurationFormat.short(context.date.timeIntervalSince(task.startedAt)) ?? "…")
                            .font(.caption)
                            .foregroundStyle(Theme.faint)
                            .monospacedDigit()
                    }
                    Button {
                        model.cancelBackgroundTask(task.id)
                    } label: {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.muted)
                    }
                    .buttonStyle(.plain)
                    .help("Stop this background task")
                    .accessibilityLabel("Stop background task")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
    }
}

struct PermissionLine: View {
    let outcome: PermissionOutcome

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: outcome.granted ? "hand.raised.beam.fill" : "hand.raised.slash.fill")
                .zoomFont(.caption)
                .foregroundStyle(outcome.granted ? Theme.success : Theme.danger)
            Text(
                ToolDisplay.summary(
                    tool: outcome.request.toolName, arguments: outcome.request.arguments, running: false
                )
            )
            .zoomFont(.caption)
            .foregroundStyle(Theme.muted)
            Text(outcome.granted ? "allowed" : "refused")
                .zoomFont(.caption)
                .foregroundStyle(Theme.muted)
            Text("(\(outcome.scope.rawValue))").zoomFont(.caption2).foregroundStyle(Theme.faint)
            Text(outcome.reason).zoomFont(.caption2).foregroundStyle(Theme.faint).lineLimit(2)
        }
    }
}

// MARK: - Composer

/// The prompt field, as a card with its controls inside it.
///
/// **Return sends; ⇧Return and ⌘Return write a newline.** It used to be the other
/// way round, on the reasoning that prompts are multi-line — a stack trace, a list
/// of files, a paragraph — and Return-as-send costs a paragraph each time one is
/// being typed. That reasoning is right about the cost and wrong about the key:
/// every chat box on the machine sends on Return, so a Return that quietly writes
/// a newline reads as a broken Send, and the fix is the modifier every one of
/// those boxes uses for the rarer keypress.
///
/// **A disabled Send says why.** It used to be a greyed button next to a finished
/// prompt, and the only way to learn the reason was to go looking for the empty
/// working directory in the status bar. The rule lives in `AppModel.sendBlock`,
/// which is also `send`'s own guard, so the button cannot claim a thing the call
/// does not enforce.
///
/// **The controls are in the card, not the toolbar.** Model, thinking and
/// permission mode are the three settings of *this* prompt, and the toolbar put
/// them 60 points above the field they apply to, in a strip that overflowed into
/// a chevron.
/// Voice mode's switch: a mic that is lit while the app listens.
struct VoiceButton: View {
    @ObservedObject var voice: VoiceMode

    var body: some View {
        Button {
            voice.toggle()
        } label: {
            Image(systemName: voice.isOn ? "waveform.circle.fill" : "mic")
                .font(.system(size: voice.isOn ? 15 : 12, weight: .medium))
                .foregroundStyle(voice.isOn ? Theme.accent : Theme.muted)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .keyboardShortcut("v", modifiers: [.command, .shift])
        .help(voice.isOn ? "End voice mode (⇧⌘V)" : "Talk to the agent: hands-free, and you can interrupt it (⇧⌘V)")
        .accessibilityLabel(voice.isOn ? "End voice mode" : "Start voice mode")
    }
}

/// Live mode's switch: it hears, sees the screen and talks, all at once.
struct LiveButton: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var live: LiveMode

    var body: some View {
        Button {
            model.toggleLive()
        } label: {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: live.isOn ? 14 : 12, weight: .medium))
                .foregroundStyle(live.isOn ? Theme.accent : Theme.muted)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .disabled(!model.connected || model.busy && !live.isOn)
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .help(live.isOn
            ? "End live mode (⇧⌘L)"
            : "Live mode: talk naturally while it watches your screen, answers aloud and works the Mac for you (⇧⌘L)")
        .accessibilityLabel(live.isOn ? "End live mode" : "Start live mode")
    }
}

/// While live mode is on: what it is doing and saying. When it stopped on a problem, the problem.
struct LiveBar: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var live: LiveMode

    var body: some View {
        if live.isOn {
            HStack(spacing: 8) {
                Circle()
                    .fill(live.phase == .speaking ? Theme.accent : live.phase == .listening ? Theme.success : Theme.faint)
                    .frame(width: 8, height: 8)
                Text(live.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
                Text(live.detail)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.toggleLive()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("End live mode")
                .accessibilityLabel("End live mode")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Live mode: \(live.title)")
        } else if let problem = live.problem {
            HStack(spacing: 6) {
                Image(systemName: "mic.slash")
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
                Text("Live mode stopped: \(problem)")
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
                    .lineLimit(3)
                Spacer(minLength: 4)
                Button("Dismiss") { live.problem = nil }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
        }
    }
}

/// Work the Mac by voice: lit while what is said moves the mouse and types.
struct PilotButton: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Button {
            model.togglePilot()
        } label: {
            Image(systemName: model.pilot ? "cursorarrow.rays" : "cursorarrow")
                .font(.system(size: model.pilot ? 14 : 12, weight: .medium))
                .foregroundStyle(model.pilot ? Theme.accent : Theme.muted)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .disabled(!model.connected)
        .help(model.pilot
            ? "Stop working the Mac (⌃⌥Space)"
            : "Work the Mac by voice: say what to do and it clicks and types for you. Press Esc twice, or use the mouse, to stop it (⌃⌥Space from any app)")
        .accessibilityLabel(model.pilot ? "Stop working the Mac by voice" : "Work the Mac by voice")
    }
}

/// While voice mode is on: what it is doing, what it hears, and which language
/// it listens for. When it stopped on a problem, the problem.
struct VoiceBar: View {
    @ObservedObject var voice: VoiceMode

    var body: some View {
        if voice.isOn {
            HStack(spacing: 8) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(voice.heard.isEmpty ? Theme.faint : Color.primary)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Picker("Language", selection: $voice.language) {
                    ForEach(VoiceLanguage.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("What the speech recogniser listens for: Auto hears English and Chinese, a turn at a time")
                if !voice.echoCancelling, voice.listenWhileSpeaking || voice.echoState == .learning {
                    Button {
                        voice.listenWhileSpeaking.toggle()
                    } label: {
                        Image(systemName: voice.listenWhileSpeaking ? "headphones" : "ear.trianglebadge.exclamationmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(voice.listenWhileSpeaking ? Color.accentColor : Theme.muted)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(voice.listenWhileSpeaking
                        ? "Always listening while it speaks. If it stops itself, it is hearing its own voice; click to listen only once it can tell your voice from its own."
                        : "Learning to tell your voice from its own, which takes a few seconds of a reply. Click to listen while it speaks anyway, with headphones or a mic close to your mouth.")
                    .accessibilityLabel(voice.listenWhileSpeaking ? "Stop listening while it speaks" : "Listen while it speaks")
                }
                if voice.phase == .speaking {
                    Button {
                        voice.interrupt()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("Stop the reply")
                    .accessibilityLabel("Stop the reply")
                }
                Button {
                    voice.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("End voice mode")
                .accessibilityLabel("End voice mode")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Voice mode: \(label)")
        } else if let problem = voice.problem {
            HStack(spacing: 6) {
                Image(systemName: "mic.slash")
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
                Text("Voice mode stopped: \(problem)")
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("Dismiss") { voice.problem = nil }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private var label: String {
        switch voice.phase {
        case .off: return "Off"
        case .starting: return "Starting…"
        case .listening: return "Listening"
        case .hearing: return "Hearing you"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        }
    }

    private var detail: String {
        if voice.testRecording { return "● recording a 40-second echo test: talk over the reply" }
        if !voice.heard.isEmpty { return voice.heard }
        switch voice.phase {
        case .speaking where !voice.canTalkOver:
            return "learning how this room sounds: press stop to interrupt for now"
        case .speaking: return "speak to interrupt"
        case .listening where !voice.lastSent.isEmpty: return "“\(voice.lastSent)”"
        case .listening: return "go ahead and talk"
        default: return voice.lastSent.isEmpty ? "" : "“\(voice.lastSent)”"
        }
    }

    private var color: Color {
        switch voice.phase {
        case .hearing: return Theme.success
        case .speaking: return Theme.accent
        case .thinking: return Theme.warning
        default: return Theme.faint
        }
    }
}

struct ComposerCard: View {
    @EnvironmentObject var model: AppModel
    // Keep edits inside the composer. A binding to RootView invalidates the
    // NavigationSplitView detail on every keystroke, disrupting the native
    // field editor's first responder while the user is typing.
    @State private var draft: String
    /// Images pasted or dropped into the composer, held until Send. The wire
    /// carries base64 strings, so the row holds the encoded form and a thumbnail
    /// for the chip.
    @State private var attachments: [PastedImage] = []
    @FocusState private var promptFocused: Bool

    init(prompt: String = "") {
        _draft = State(initialValue: prompt)
    }

    private var enabled: Bool {
        model.sendBlock(draft, hasImages: !attachments.isEmpty) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                HStack(spacing: 8) {
                    ForEach(attachments) { item in
                        ZStack(alignment: .topTrailing) {
                            Image(nsImage: item.thumbnail)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
                                .hairline(Theme.radiusSmall, color: Theme.edge)
                            Button {
                                attachments.removeAll { $0.id == item.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Color.white, Theme.danger)
                            }
                            .buttonStyle(.plain)
                            .padding(3)
                            .help("Remove this image")
                            .accessibilityLabel("Remove attached image")
                        }
                    }
                    Text("\(attachments.count) image\(attachments.count == 1 ? "" : "s") attached")
                        .font(.caption2)
                        .foregroundStyle(Theme.muted)
                }
            }

            if !model.backgroundTasks.isEmpty {
                BackgroundTasksBar()
            }

            if !model.pendingSteers.isEmpty {
                PendingSteersBar()
            }

            VoiceBar(voice: model.voice)
            LiveBar(live: model.live)

            TextField(
                model.pilot ? "Say or type what to do on your Mac…" : model.canSteer ? "Steer the agent — it reads this at its next step…" : "Ask for something…",
                text: $draft, axis: .vertical
            )
                .focused($promptFocused)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .font(.body)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous)
                        .strokeBorder(promptFocused ? Theme.accent : Theme.hairline, lineWidth: 1)
                )
                .background(ComposerAnchor())
                .onSubmit(submit)
                // Open while the agent works: what is typed then steers it.
                .disabled(model.busy && !model.canSteer)

            HStack(spacing: 8) {
                ModelMenu()
                ThinkingMenu()
                ModeMenu()
                ContextMeter()
                SpeedMeter()
                Button {
                    addClipboardImage()
                } label: {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .help("Paste an image from the clipboard")
                .accessibilityLabel("Paste image from clipboard")
                .disabled(model.busy && !model.canSteer)
                VoiceButton(voice: model.voice)
                    .disabled(model.live.isOn)
                PilotButton()
                LiveButton(live: model.live)
                if let reason = visibleReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                trailing
            }
        }
        // The app's event monitor and the Edit menu post this; the composer owns
        // the attachments and does the conversion.
        .onReceive(NotificationCenter.default.publisher(for: .solocoderPasteImage)) { _ in
            addClipboardImage()
        }
        .onChange(of: model.returnedDraft) { _, returned in
            guard let returned else { return }
            draft = draft.isEmpty ? returned : "\(returned)\n\(draft)"
            model.returnedDraft = nil
        }
        .padding(12)
        .frame(maxWidth: Theme.columnWidth)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .hairline(Theme.radius, color: Theme.edge)
        // Lifted off the canvas it now shares a colour with.
        .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder private var trailing: some View {
        if model.transcript.state.isRunning {
            if model.canSteer, enabled {
                sendButton
            }
            Button {
                model.cancel()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30, height: 30)
                    .background(Theme.fillRaised, in: Circle())
            }
            .buttonStyle(.plain)
            .help("Cancel this run")
            .accessibilityLabel("Stop run")
        } else {
            sendButton
        }
    }

    private var sendButton: some View {
        Button {
            send()
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Theme.faint)
                .frame(width: 30, height: 30)
                .background(enabled ? Theme.accent : Theme.fillRaised, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(
            model.sendBlock(draft, hasImages: !attachments.isEmpty).map(\.reason)
                ?? (model.canSteer
                    ? "↵ sends it to the agent for its next step, ⇧↵ writes a new line"
                    : "↵ sends, ⇧↵ writes a new line")
        )
        .accessibilityLabel(model.canSteer ? "Send to the running agent" : "Send prompt")
    }

    /// The reason worth showing.
    ///
    /// Only the two the user cannot see for themselves: a dead service, and a
    /// scope nothing can run in. `busy` already has a Cancel button in its place,
    /// and an empty field next to a disabled Send explains itself — a caption for
    /// every state is a caption bar.
    private var visibleReason: String? {
        guard let block = model.sendBlock(draft, hasImages: !attachments.isEmpty) else { return nil }
        switch block {
        case .notConnected, .noWorkingDir: return block.reason
        case .busy, .emptyDraft: return nil
        }
    }

    /// Return sends; a modifier writes the newline.
    ///
    /// `onSubmit` reports that a submit happened and not which key caused it, so
    /// the modifier comes from AppKit's current event flags, which are current
    /// for the whole of the dispatch that is calling this.
    ///
    /// Shift is the newline key every chat box uses; ⌘ is kept because it is what
    /// this box did before, and a user who learned it should not find it sending.
    /// Option is in the list because SwiftUI's own vertical field inserts a newline
    /// on Option-Return, and the two possible failures are not equal: appending
    /// when AppKit already inserted costs a blank line in a prompt, and not
    /// appending when it did not costs a key that does nothing — the complaint this
    /// flip exists to answer.
    private func submit() {
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.shift) || flags.contains(.command) || flags.contains(.option) {
            draft.append("\n")
            return
        }
        send()
    }

    private func send() {
        let text = draft
        let images = attachments.map(\.pngBase64)
        // Ask the core first, and clear only when the prompt went. A refused send
        // used to eat the words on its way out: the card explained a prompt that
        // was already gone, and the timeline had no row for it either.
        guard model.send(text, images: images) == nil else { return }
        draft = ""
        attachments = []
        // …and again on the next main-actor turn.
        //
        // Measured on this box: a vertical `TextField` keeps its text when its
        // binding is written from inside its own `onSubmit`. The send lands — the
        // prompt is in the timeline, the run starts — and the field still holds
        // the prompt, so the next Return sends it a second time. The immediate
        // write is the one that is correct in principle; the deferred one is the
        // one SwiftUI honours, and the pair costs nothing.
        Task { @MainActor in draft = "" }
    }

    /// The composer's attach button, and the fallback when a keyboard paste is
    /// not routed through `onPasteCommand`: the pasteboard is the same source.
    private func addClipboardImage() {
        let data = ClipboardImage.data()
        guard !data.isEmpty else {
            model.banner = "the clipboard has no image"
            return
        }
        let images = data.compactMap(pastedImage(from:))
        guard !images.isEmpty else {
            model.banner = "the clipboard image could not be read"
            return
        }
        attachments.append(contentsOf: images)
    }

}

/// An image the composer will send. `pngBase64` is what `run.start`'s `images`
/// takes; `thumbnail` is only the chip.
private struct PastedImage: Identifiable {
    let id = UUID()
    let pngBase64: String
    let thumbnail: NSImage
}

/// The clipboard as a source of images: what the composer attaches, and what
/// decides whether ⌘V is an image paste at all.
public enum ClipboardImage {
    /// Image files copied in Finder. Finder also puts the file's *icon* on the
    /// pasteboard as TIFF, so the file has to be read before the image data or
    /// the attachment is a picture of a document icon.
    private static func fileURLs(_ board: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return board.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    /// Whether ⌘V should attach an image instead of pasting text.
    ///
    /// A copy from a web page or a document carries text *and* an image, and
    /// the text is what the user meant to paste; only an image with no text
    /// beside it — a screenshot, a copied picture — or a copied image file is
    /// taken as an image paste.
    public static func shouldPasteAsImage(_ board: NSPasteboard = .general) -> Bool {
        if !fileURLs(board).isEmpty { return true }
        guard board.canReadObject(forClasses: [NSImage.self], options: nil) else { return false }
        return board.string(forType: .string) == nil
    }

    /// The bytes of each image on the pasteboard: copied files first, then the
    /// image data itself, in the order the pasteboard stores it.
    static func data(_ board: NSPasteboard = .general) -> [Data] {
        let files = fileURLs(board).compactMap { try? Data(contentsOf: $0) }
        if !files.isEmpty { return files }
        for identifier in [UTType.png.identifier, UTType.tiff.identifier, UTType.jpeg.identifier] {
            if let data = board.data(forType: NSPasteboard.PasteboardType(identifier)) { return [data] }
        }
        return []
    }
}

/// Normalize any clipboard image to a bounded PNG.
///
/// The protocol carries base64 strings with no MIME type, and the server's
/// user-message path defaults to `image/png`; sending a JPEG as PNG bytes is a
/// mismatch the model may not survive. The bound matters twice: a frame is
/// capped at 8 MB, and an image is tokens the model has to read.
private func pastedImage(from data: Data) -> PastedImage? {
    guard let source = NSImage(data: data) else { return nil }
    let width = source.size.width
    let height = source.size.height
    guard width > 0, height > 0 else { return nil }
    let maxSide: CGFloat = 1_400
    let scale = min(1, maxSide / max(width, height))
    let target = NSSize(
        width: max(1, (width * scale).rounded()),
        height: max(1, (height * scale).rounded())
    )
    let resized = NSImage(size: target, flipped: false) { rect in
        source.draw(
            in: rect,
            from: NSRect(origin: .zero, size: source.size),
            operation: .copy,
            fraction: 1
        )
        return true
    }
    guard let tiff = resized.tiffRepresentation,
        let bitmap = NSBitmapImageRep(data: tiff),
        let png = bitmap.representation(using: .png, properties: [:])
    else { return nil }
    return PastedImage(pngBase64: png.base64EncodedString(), thumbnail: resized)
}

/// A setting of this prompt, shown as its current value.
///
/// A `Menu` and not a `Picker`: three of these in a toolbar `Picker` row is a
/// strip of 165-point boxes, and the value that matters is the one currently
/// chosen, which a label states and a `Picker` with `labelsHidden` does not.
struct SettingMenu: View {
    let title: String
    let systemImage: String
    let value: String
    let help: String
    let options: [String]
    let chosen: String
    let choose: (String) -> Void
    /// A way to re-ask for the list. The options are a snapshot of the last
    /// `model.list`, and a model that appeared on the LAN box five minutes ago
    /// is not in it; without this the only way to see one is to restart the app.
    var refresh: (() -> Void)? = nil
    /// Options filed under submenus, after the flat ones: the model menu's
    /// providers. A submenu holding the chosen option is checked too, so the
    /// top level still says where the current value lives.
    var groups: [SettingMenuGroup] = []

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                item(option, title: option)
            }
            if !groups.isEmpty {
                Divider()
                ForEach(groups) { group in
                    Menu {
                        ForEach(group.options, id: \.value) { option in
                            item(option.value, title: option.title)
                        }
                    } label: {
                        if group.options.contains(where: { $0.value == chosen }) {
                            Label(group.title, systemImage: "checkmark")
                        } else {
                            Text(group.title)
                        }
                    }
                }
            }
            if refresh != nil {
                Divider()
                Button("Refresh", systemImage: "arrow.clockwise") { refresh?() }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage).font(.system(size: 10))
                Text(value).font(.caption).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        // The window's accent is violet, and a borderless menu tints its label
        // with the accent: these are the settings of the prompt, not the
        // window's one coloured thing, so they take the muted ink.
        .tint(Theme.muted)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }

    private func item(_ value: String, title: String) -> some View {
        Button {
            choose(value)
        } label: {
            if value == chosen {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

struct SettingMenuGroup: Identifiable {
    struct Option {
        /// What `choose` receives.
        let value: String
        let title: String
    }

    let id: String
    let title: String
    let options: [Option]
}

struct ModelMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        SettingMenu(
            title: "Model",
            systemImage: "cube.box",
            value: model.selectedModel.isEmpty ? "router's choice" : model.selectedModel,
            help: "The model for the next run. \(model.modelPolicy)",
            options: ["(router's choice)"],
            chosen: model.selectedModel.isEmpty ? "(router's choice)" : model.selectedModel,
            choose: { choice in
                model.chooseModel(choice == "(router's choice)" ? "" : choice)
            },
            refresh: {
                Task { await model.refreshModels() }
            },
            // The provider is the submenu, so a row needs only the model's name.
            groups: ModelGroup.grouping(model.modelRows).map { group in
                SettingMenuGroup(
                    id: group.provider,
                    title: group.title,
                    options: group.rows.map { .init(value: $0.key, title: $0.model) }
                )
            }
        )
    }
}

/// "12.1k / 262k": how much of the model's window the conversation fills,
/// with a ring that turns orange near the compaction point. Hidden until there
/// is a conversation to measure.
struct ContextMeter: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let used = model.contextUsed {
            let window = model.contextWindow
            let fraction = window.map { min(1, Double(used) / Double(max($0, 1))) }
            HStack(spacing: 5) {
                if let fraction {
                    ZStack {
                        Circle().stroke(Theme.hairline, lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: fraction)
                            .stroke(tint(used), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 11, height: 11)
                }
                Text(window.map { "\(Self.short(used)) / \(Self.short($0))" } ?? Self.short(used))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .help(help(used: used, window: window))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Context \(help(used: used, window: window))")
        }
    }

    private func tint(_ used: Int) -> Color {
        guard let compactAt = model.compactAt else { return Theme.accent }
        if used >= compactAt { return Theme.danger }
        return Double(used) >= Double(compactAt) * 0.85 ? Theme.warning : Theme.accent
    }

    private func help(used: Int, window: Int?) -> String {
        var text = "About \(used.formatted()) tokens in use"
        if let window { text += " of a \(window.formatted())-token window" }
        text += " (history, system prompt and tools; an estimate)."
        if let compactAt = model.compactAt {
            text += " Older messages are summarised at \(compactAt.formatted())."
        }
        return text
    }

    /// 950, 12.1k, 262k, 1.0M.
    static func short(_ tokens: Int) -> String {
        switch tokens {
        case ..<1000: return "\(tokens)"
        case ..<10_000: return String(format: "%.1fk", Double(tokens) / 1000)
        case ..<1_000_000: return "\(tokens / 1000)k"
        default: return String(format: "%.1fM", Double(tokens) / 1_000_000)
        }
    }
}

/// "⚡ pp 812 · tg 41 tok/s": the latest model call's prefill and generation
/// speeds, with token counts on hover. Hidden until a provider reports them;
/// a rate the server gave nothing for is left out.
struct SpeedMeter: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let stats = model.lastStats, let label = Self.label(stats) {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.faint)
                Text(label)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .help(Self.help(stats))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Speed: \(Self.help(stats))")
        }
    }

    /// "pp 812 · tg 41 tok/s" (prefill · generation), "tg 41 tok/s", or "12.1k in · 412 out".
    static func label(_ stats: MessageStats) -> String? {
        switch (stats.prefillTps, stats.decodeTps) {
        case let (prefill?, decode?): return "pp \(rate(prefill)) · tg \(rate(decode)) tok/s"
        case let (nil, decode?): return "tg \(rate(decode)) tok/s"
        case let (prefill?, nil): return "pp \(rate(prefill)) tok/s"
        case (nil, nil):
            guard let input = stats.inputTokens, let output = stats.outputTokens else { return nil }
            return "\(ContextMeter.short(input)) in · \(ContextMeter.short(output)) out"
        }
    }

    static func help(_ stats: MessageStats) -> String {
        var lines = ["Last model call"]
        if let prefill = stats.prefillTps { lines.append("Prefill (pp): \(rate(prefill)) tokens/s") }
        if let decode = stats.decodeTps { lines.append("Generation (tg): \(rate(decode)) tokens/s") }
        if let input = stats.inputTokens {
            var text = "Prompt: \(input.formatted()) tokens"
            if let cached = stats.cachedTokens, cached > 0 { text += " (\(cached.formatted()) cached)" }
            lines.append(text)
        }
        if let output = stats.outputTokens { lines.append("Output: \(output.formatted()) tokens") }
        if let ttft = stats.timeToFirstToken {
            lines.append(String(format: "First token after %.2fs", ttft))
        }
        return lines.joined(separator: "\n")
    }

    /// 41, 8.5, 812, 1.2k.
    static func rate(_ value: Double) -> String {
        switch value {
        case ..<10: return String(format: "%.1f", value)
        case ..<1000: return String(format: "%.0f", value)
        default: return String(format: "%.1fk", value / 1000)
        }
    }
}

struct ThinkingMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        SettingMenu(
            title: "Thinking",
            systemImage: "brain",
            value: model.reasoningEffort?.label ?? "model default",
            help:
                "How much the model may think before answering. Off answers fastest; the model's own default is the slowest thing in this app.",
            options: ["model default"] + model.availableEfforts.map(\.label),
            chosen: model.reasoningEffort?.label ?? "model default"
        ) { choice in
            // "model default" sends no `reasoning_effort` at all, which leaves
            // the server's default alone. That default is the slow path: on one
            // reasoning model it spent 686,439 characters on private reasoning
            // and produced no answer, where "off" answered in 1.1 seconds.
            model.reasoningEffort = model.availableEfforts.first { $0.label == choice }
        }
    }
}

struct ModeMenu: View {
    @EnvironmentObject var model: AppModel

    private let names: [(PermissionMode, String)] = [
        (.ask, "Ask"), (.allowReadonly, "Read-only"), (.allowAll, "Auto"),
    ]

    var body: some View {
        SettingMenu(
            title: "Tools",
            systemImage: "hand.raised",
            value: names.first { $0.0 == model.permissionMode }?.1 ?? "Ask",
            help: "Ask prompts before a risky tool. Read-only refuses writes without asking. Auto approves every risky tool without a prompt. It is not OS-sandboxed yet, so use it only for tasks you trust.",
            options: names.map(\.1),
            chosen: names.first { $0.0 == model.permissionMode }?.1 ?? "Ask"
        ) { choice in
            if let mode = names.first(where: { $0.1 == choice })?.0 { model.permissionMode = mode }
        }
    }
}

// MARK: - Permission sheet

struct PermissionSheet: View {
    @EnvironmentObject var model: AppModel
    let request: PermissionRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Theme.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Allow \(request.toolName)?")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text(request.reason)
                        .font(.callout)
                        .foregroundStyle(Theme.muted)
                }
            }
            ScrollView {
                ArgumentSections(
                    sections: ToolDisplay.sections(tool: request.toolName, arguments: request.arguments),
                    prominent: true
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
            .padding(10)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .hairline(Theme.radiusSmall, color: Theme.hairline)

            HStack(spacing: 8) {
                Button("Deny") { model.answer(granted: false, scope: .once) }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Deny always") { model.answer(granted: false, scope: .never) }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Allow once") { model.answer(granted: true, scope: .once) }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                Button("Allow for session") {
                    model.answer(granted: true, scope: .session)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.accent)
                .keyboardShortcut(.return, modifiers: .command)
                Button("Auto-approve all") {
                    // The mode switch answers this prompt and makes every
                    // later risky tool in the run run without asking.
                    model.permissionMode = .allowAll
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.muted)
                .help("Stop asking for approval in this run. This is not an OS sandbox.")
            }
            Text("The run is paused until you answer.")
                .font(.caption2)
                .foregroundStyle(Theme.faint)
        }
        .padding(16)
        .frame(width: 460)
    }
}

// MARK: - Small pieces

struct ContentUnavailable: View {
    let title: String
    let detail: String
    /// The scope, on its own line: a path is not prose. Wrapped inside the
    /// sentence it breaks at a slash the reader cannot see, and the path is the
    /// one thing in this empty state that has to be copied.
    var scope: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 2)
            Text(title).font(.title3).fontWeight(.semibold)
            Text(detail)
                .font(.callout)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if let scope {
                Text(scope)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Theme.faint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(scope)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .padding(.top, 2)
            }
            Text("↵ sends · ⇧↵ writes a new line")
                .font(.caption2)
                .foregroundStyle(Theme.faint)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}

/// A tool call's arguments, as the core renders them.
///
/// The folding is in `ToolDisplay`, in the core, where a check can reach it:
/// what a `bash` prompt shows is the thing the user is asked to decide on, and a
/// view is not a place an automated check can look. This view only draws the
/// blocks the core produced.
///
/// `prominent` is the permission sheet: there the command is the decision, so it
/// is body text. In a tool row it is history, so it is caption text.
struct ArgumentSections: View {
    let sections: [ToolDisplay.Section]
    var prominent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if sections.isEmpty {
                Text("(no arguments)").zoomFont(.caption).foregroundStyle(Theme.muted)
            }
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                VStack(alignment: .leading, spacing: 2) {
                    if !section.label.isEmpty {
                        Text(section.label)
                            .zoomFont(.caption2)
                            .foregroundStyle(Theme.faint)
                    }
                    switch section.style {
                    case .code:
                        Text(Theme.highlighted(section.text, language: section.language))
                            .zoomFont(.system(prominent ? .body : .caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    case .text:
                        Text(section.text)
                            .zoomFont(prominent ? .callout : .caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    case .note:
                        Text(section.text)
                            .zoomFont(.caption2)
                            .foregroundStyle(Theme.faint)
                    }
                }
            }
        }
    }
}

/// Copy a block of text, with a mark that says it happened.
///
/// The pasteboard write is silent. A button that gives no sign of success is a
/// button the user presses twice, and the second press is a second `clearContents`
/// — which is how a copy button eats the thing the user copied from somewhere
/// else while looking at it. The mark is the point; the icon is the one the
/// fenced code blocks already used, so the two copy affordances are one idiom.
struct CopyButton: View {
    let text: String
    var label = "this"
    @State private var copied = false

    var body: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .foregroundStyle(copied ? Theme.success : Theme.muted)
        }
        .buttonStyle(.borderless)
        .controlSize(.mini)
        .help("Copy \(label)")
        .accessibilityLabel("Copy \(label)")
    }
}
