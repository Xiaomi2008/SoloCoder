import AVFoundation
import SwiftUI
import VisionKit

/// The Mac's tab: what waits for an answer, what is going, and what was done.
struct MacView: View {
    @EnvironmentObject var mac: MacStore
    @EnvironmentObject var voice: VoiceMode
    @State private var path: [JobRoute] = []
    /// On an iPad: the job beside the list.
    @State private var shown: JobRoute?
    @State private var begun = 0
    @State private var scanning = false
    @State private var forgetting = false
    @State private var renaming = false
    @State private var newName = ""

    enum JobRoute: Hashable { case new(Int), session(String) }

    var body: some View {
        Group {
            if Device.isPad, mac.status != .unpaired {
                NavigationSplitView { home } detail: {
                    NavigationStack {
                        // A view for each, as it keeps what is typed and which job it began.
                        if let shown { job(shown).id(shown) } else {
                            ContentUnavailableView("No job is open", systemImage: "desktopcomputer", description: Text("Choose one on the left, or start a new one."))
                        }
                    }
                }
            } else {
                NavigationStack(path: $path) { home.navigationDestination(for: JobRoute.self) { job($0) } }
            }
        }
        // Covered and not taken away: what is half typed is still there after.
        .disabled(covered).opacity(covered ? 0 : 1).accessibilityHidden(covered)
        .overlay { if covered { LockedMac() } }
        .sheet(isPresented: $scanning) { PairView() }
        // What was open is the other Mac's.
        .onChange(of: mac.mac?.device) { path = []; shown = nil; voice.stop() }
        .alert("My Mac", isPresented: Binding(get: { !covered && mac.problem != nil }, set: { if !$0 { mac.problem = nil } })) {
            Button("OK") {}
        } message: { Text(mac.problem ?? "") }
    }

    private var covered: Bool { mac.mac != nil && mac.locked }

    private func job(_ route: JobRoute) -> JobView {
        if case .session(let id) = route { JobView(session: id) } else { JobView(session: nil) }
    }

    private func begin() {
        begun += 1
        if Device.isPad { shown = .new(begun) } else { path = [.new(begun)] }
    }

    private var home: some View {
        Group { if mac.status == .unpaired { unpaired } else { list } }
            .navigationTitle(mac.mac?.title ?? "My Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if mac.status != .unpaired {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu("Options", systemImage: "ellipsis.circle") {
                            if mac.macs.count > 1 {
                                Picker("Mac", selection: Binding(get: { mac.mac?.id ?? "" }, set: { mac.change(to: $0) })) {
                                    ForEach(mac.macs.sorted { ($0.title, $0.id) < ($1.title, $1.id) }) { Label(name($0), systemImage: "desktopcomputer").tag($0.id) }
                                }
                                .pickerStyle(.inline)
                            }
                            Button("Pair another Mac", systemImage: "plus") { scanning = true }
                            Button("Rename this Mac", systemImage: "pencil") { newName = mac.mac?.title ?? ""; renaming = true }
                            AutoToggle()
                            Button("Forget this Mac", systemImage: "trash", role: .destructive) { forgetting = true }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("New job", systemImage: "square.and.pencil") { begin() }
                            .keyboardShortcut("n").disabled(mac.status != .connected || mac.folders.isEmpty)
                    }
                }
            }
            .alert("Rename this Mac", isPresented: $renaming) {
                TextField(mac.mac?.name ?? "Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { mac.rename(to: newName) }
            } message: { Text("Only on this \(Device.name). Leave it empty for the Mac's own name.") }
            .confirmationDialog("Forget this Mac?", isPresented: $forgetting, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { mac.forget() }
            } message: { Text("To pair again you need a new code from the Mac. Also unpair this \(Device.name) there, in Settings.") }
    }

    /// Two may have the same name.
    private func name(_ one: PairedMac) -> String {
        mac.macs.contains { $0.title == one.title && $0.id != one.id } ? "\(one.title) (\(one.host))" : one.title
    }

    private var unpaired: some View {
        ContentUnavailableView {
            Label("Work on your Mac from here", systemImage: "desktopcomputer")
        } description: {
            Text("SoloCoder on your Mac does the work. You ask, watch, and approve from this \(Device.name).\n\nOn the Mac, open SoloCoder's Settings, turn on iPhone remote control, and choose Pair an iPhone.\(Device.isPad ? " It is the same for an iPad." : "")")
        } actions: {
            Button("Scan the code") { scanning = true }.buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder private var list: some View {
        if Device.isPad { dressed(List(selection: $shown) { rows }) } else { dressed(List { rows }) }
    }

    @ViewBuilder private var rows: some View {
        if case .failed(let why) = mac.status {
            Section {
                Label(why, systemImage: "wifi.exclamationmark").font(.footnote).foregroundStyle(.orange)
                Button("Try again") { mac.retry() }
            }
        } else if mac.status == .connecting {
            HStack(spacing: 10) { ProgressView(); Text("Connecting to your Mac…").foregroundStyle(.secondary) }
        } else if mac.folders.isEmpty {
            Text("No folders are shared with this \(Device.name). Add one on the Mac, in SoloCoder's Settings.").foregroundStyle(.secondary)
        }
        let going = mac.runs.filter(\.working)
        if !going.isEmpty {
            Section("Working") {
                ForEach(going) { run in
                    NavigationLink(value: JobRoute.session(run.session)) {
                        HStack(spacing: 12) {
                            if mac.asks.contains(where: { $0.run == run.id }) {
                                Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityLabel("Needs your answer")
                            } else {
                                ProgressView()
                            }
                            row(mac.title(run.session), URL(filePath: run.folder).lastPathComponent)
                        }
                    }
                }
            }
        }
        let done = mac.saved.filter { s in !going.contains { $0.session == s.id } }
        if !done.isEmpty {
            Section("Chats on your Mac") {
                ForEach(done) { s in
                    NavigationLink(value: JobRoute.session(s.id)) { row(s.title, s.updated.formatted(.relative(presentation: .named))) }
                }
            }
        }
    }

    private func dressed(_ list: some View) -> some View {
        list.refreshable { await mac.refresh() }
        .overlay {
            if mac.status == .connected, !mac.folders.isEmpty, mac.runs.allSatisfy({ !$0.working }), mac.saved.isEmpty {
                ContentUnavailableView {
                    Label("Nothing here yet", systemImage: "desktopcomputer")
                } description: {
                    Text("Ask SoloCoder on your Mac to do something.")
                } actions: {
                    Button("Start a job") { begin() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).lineLimit(1)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct LockedMac: View {
    @EnvironmentObject var mac: MacStore

    var body: some View {
        ContentUnavailableView {
            Label("My Mac is locked", systemImage: "lock.fill")
        } description: {
            Text("SoloCoder checks that it is you, with Face ID or this \(Device.name)'s passcode.")
        } actions: {
            Button("Unlock") { Task { await mac.unlock(asked: true) } }.buttonStyle(.borderedProminent).disabled(mac.unlocking)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground), ignoresSafeAreaEdges: .all)
        .accessibilityAddTraits(.isModal)
    }
}

struct JobView: View {
    @EnvironmentObject var mac: MacStore
    @EnvironmentObject var voice: VoiceMode
    /// Nil until a new job's first request is sent.
    @State var session: String?
    @State private var text = ""
    @State private var images: [Data] = []
    @State private var note: String?
    @State private var sending = false

    /// In one message: the Mac takes no more than 8 MB at once.
    private static let mostPictures = 4

    private var run: MacStore.Run? { mac.working(session) }
    private var ask: Ask? { mac.asks.first { a in mac.runs.contains { $0.id == a.run && $0.session == session } } }

    var body: some View {
        let steps = session.flatMap { mac.jobs[$0]?.steps } ?? []
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(steps) { StepView(step: $0) }
                if run != nil, ask == nil {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(mac.auto == true ? "Working, with auto-approve on." : run?.trusted == true ? "Working. You approved this job; Stop ends it." : "Working…").font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if steps.isEmpty {
                if session == nil {
                    ContentUnavailableView("What should it do?", systemImage: "hammer", description: Text(mac.auto == true ? "It works on your Mac. Auto-approve is on: it asks you only before what is hard to undo." : "It works on your Mac and asks you before it changes or runs anything."))
                } else if run == nil { ProgressView() }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if mac.status != .connected { offline }
                if voice.isOn("job") { VoiceBar(waiting: ask == nil ? nil : "Waiting for you to approve or refuse.") }
                if let ask { AskCard(ask: ask, folder: run?.folder ?? "", trusted: run?.trusted ?? false).id(ask.id) } else if !voice.isOn("job") { composer }
            }
            .frame(maxWidth: .infinity).background(.bar)
        }
        .navigationTitle(session.map(mac.title) ?? "New job").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let auto = mac.auto {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu(auto ? "Auto-approve is on" : "Auto-approve is off", systemImage: auto ? "bolt.fill" : "bolt.slash") { AutoToggle() }
                        .tint(auto ? .orange : .secondary)
                }
            }
            if let session, run != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Stop", systemImage: "stop.fill", role: .destructive) { Task { await mac.stop(session) } }
                }
            }
        }
        .onDisappear { if voice.isOn("job") { voice.stop() } }
        .task(id: mac.status) {
            guard let session, mac.status == .connected else { return }
            if let last = mac.runs.last(where: { $0.session == session }), mac.folders.contains(last.folder) { mac.folder = last.folder }
            await mac.open(session)
        }
    }

    private var offline: some View {
        Label("Not connected. Work on the Mac goes on.", systemImage: "wifi.slash")
            .font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if run == nil {
                HStack(spacing: 14) {
                    Menu {
                        Picker("Folder", selection: $mac.folder) {
                            ForEach(mac.folders, id: \.self) { Text(URL(filePath: $0).lastPathComponent).tag($0) }
                        }
                    } label: { Label(mac.folder.isEmpty ? "No folder" : URL(filePath: mac.folder).lastPathComponent, systemImage: "folder") }
                    Menu {
                        Picker("Model", selection: $mac.model) {
                            Text("The Mac's choice").tag("")
                            ForEach(mac.models) { Text("\($0.name) (\($0.provider))").tag($0.id) }
                        }
                    } label: { Label(mac.models.first { $0.id == mac.model }?.name ?? "The Mac's choice", systemImage: "cpu") }
                }
                .font(.caption).lineLimit(1)
            }
            if let note { Text(note).font(.footnote).foregroundStyle(.orange) }
            PictureStrip(images: $images)
            HStack(alignment: .bottom, spacing: 10) {
                PictureButton(chosen: add)
                MessageField(placeholder: run == nil ? "Ask for something" : "Tell it something while it works", text: $text, onPictures: add)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                if text.isEmpty, images.isEmpty {
                    Button("Voice mode", systemImage: "mic.circle.fill") { talk() }
                        .labelStyle(.iconOnly).font(.title).disabled(sending || mac.status != .connected || mac.folder.isEmpty)
                } else {
                    Button("Send", systemImage: "arrow.up.circle.fill") { Task { await send() } }
                        .labelStyle(.iconOnly).font(.title).disabled(!ready).keyboardShortcut(.return)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: 760)
        .onChange(of: images.count) { old, new in if new < old { note = nil } }
    }

    private var ready: Bool {
        !sending && mac.status == .connected && !mac.folder.isEmpty
            && (!images.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Larger than in a chat: most are screenshots, with words to read. Any model may
    /// be sent one, as the Mac does not know which can see; it asks a blind one again without.
    private func add(_ pictures: [Data]) {
        let small = pictures.compactMap { Picture.shrink($0, side: 1600) }
        let room = Self.mostPictures - images.count
        images += small.prefix(room)
        note = small.count > room ? "At most \(Self.mostPictures) pictures in one message." : nil
    }

    private func talk() {
        let mac = mac, voice = voice
        mac.spokenSession = session
        voice.start("job", send: { text in
            Task { if let id = await mac.say(text, to: mac.spokenSession) { session = id } }
        }, cancel: {
            if let id = mac.spokenSession { Task { await mac.stop(id) } }
        }, said: { mac.said(in: mac.spokenSession) })
        mac.onReply = { voice.observe($0) }
    }

    private func send() async {
        sending = true
        defer { sending = false }
        let asked = text, shown = images
        (text, images, note) = ("", [], nil)
        if let id = await mac.send(asked.trimmingCharacters(in: .whitespacesAndNewlines), to: session, images: shown) { session = id } else {
            if text.isEmpty { text = asked }
            if images.isEmpty { images = shown }
        }
    }
}

struct StepView: View {
    let step: Step
    @State private var open = false

    var body: some View {
        switch step.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(Array(step.pictures.enumerated()), id: \.offset) { _, data in
                    if let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 220, maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 14)).accessibilityLabel("Picture")
                    }
                }
                if !step.text.isEmpty {
                    Text(step.text).textSelection(.enabled)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 40)
        case .text: MarkdownText(source: step.text).frame(maxWidth: .infinity, alignment: .leading)
        case .thinking:
            DisclosureGroup("Thoughts", isExpanded: $open) {
                Text(step.text).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            }
            .font(.footnote).tint(.secondary)
        case .note: Text(step.text).font(.footnote).foregroundStyle(.secondary)
        case .problem: Label(step.text, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
        case .tool(let name, let state):
            DisclosureGroup(isExpanded: $open) {
                VStack(alignment: .leading, spacing: 8) {
                    if !step.text.isEmpty { code(step.text) }
                    if !step.output.isEmpty { code(step.output.count > 6_000 ? "…" + step.output.suffix(6_000) : step.output) }
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 8) {
                    switch state {
                    case .running: ProgressView().controlSize(.small)
                    case .done: Image(systemName: "checkmark").foregroundStyle(.green).accessibilityLabel("Done")
                    case .failed: Image(systemName: "xmark").foregroundStyle(.red).accessibilityLabel("Failed")
                    }
                    Text(name.replacingOccurrences(of: "_", with: " ")).bold()
                    Text(step.text).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                .font(.system(.footnote, design: .monospaced))
            }
            .tint(.secondary)
        }
    }

    private func code(_ text: String) -> some View {
        Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Auto-approve, on or off. Not there when the Mac's SoloCoder does not know it.
struct AutoToggle: View {
    @EnvironmentObject var mac: MacStore

    var body: some View {
        if let auto = mac.auto {
            Toggle(isOn: Binding(get: { auto }, set: { on in Task { await mac.setAuto(on) } })) {
                Label("Auto-approve", systemImage: auto ? "bolt.fill" : "bolt")
                Text("Asks only before what is hard to undo")
            }
            .disabled(mac.status != .connected)
        }
    }
}

/// The whole of what is asked, never cut short: a yes covers what is on this card.
struct AskCard: View {
    @EnvironmentObject var mac: MacStore
    let ask: Ask
    let folder: String
    var trusted = false
    @State private var answering = false
    @State private var height: CGFloat = 320

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(ask.title, systemImage: "hand.raised.fill").font(.headline).foregroundStyle(.orange)
            ScrollView {
                details.background(GeometryReader { g in
                    Color.clear.onAppear { height = g.size.height }.onChange(of: g.size.height) { height = $1 }
                })
            }
            .scrollIndicators(.visible).scrollIndicatorsFlash(onAppear: true).scrollBounceBehavior(.basedOnSize)
            .frame(height: min(height, 320))
            if height > 320 { Text("Scroll to read all of it.").font(.caption).foregroundStyle(.orange) }
            HStack(spacing: 12) {
                Button { answer(false) } label: { Text("Refuse").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                Button { answer(true) } label: { Label("Approve", systemImage: ask.needsFace ? "faceid" : "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large).disabled(answering || mac.status != .connected)
            if ask.offersJob {
                Button { answer(true, job: true) } label: { Label("Approve for this job", systemImage: "faceid").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large).disabled(answering || mac.status != .connected)
                Text("Then it edits files and runs commands without asking until it finishes. It still asks before most commands that delete, push, install or go online.")
                    .font(.caption).foregroundStyle(.secondary)
                if mac.auto == false {
                    Button("Auto-approve every job…") { answering = true; Task { await mac.setAuto(true); answering = false } }
                        .font(.footnote).disabled(answering || mac.status != .connected)
                }
            } else if let why = ask.alwaysAsked, trusted {
                Text("This is always asked: \(why).").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(16).frame(maxWidth: 760)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ask.parts.enumerated()), id: \.offset) { _, part in
                Text(part.label).font(.caption).foregroundStyle(.secondary)
                Text(part.text).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
            Text("In \(folder)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func answer(_ granted: Bool, job: Bool = false) {
        answering = true
        Task { await mac.answer(ask, granted, job: job); answering = false }
    }
}

/// Reads the code on the Mac's screen.
struct PairView: View {
    @EnvironmentObject var mac: MacStore
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
    @State private var camera = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if camera, DataScannerViewController.isSupported {
                    Scanner { found($0) }.clipShape(RoundedRectangle(cornerRadius: 20))
                } else {
                    ContentUnavailableView("No camera", systemImage: "camera", description: Text("Allow SoloCoder to use the camera in the \(Device.name)'s Settings."))
                }
                if pairing { HStack { ProgressView(); Text("Pairing…") } }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center) }
                Text("On the Mac: SoloCoder → Settings → iPhone remote control → Pair an iPhone.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
            .navigationTitle("Scan the code").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task { camera = await AVCaptureDevice.requestAccess(for: .video) }
    }

    private func found(_ text: String) {
        guard !pairing else { return }
        guard let code = PairingCode(text) else { problem = "That is not a SoloCoder pairing code."; return }
        pairing = true
        problem = nil
        Task {
            do { try await mac.pair(code); dismiss() } catch { problem = error.localizedDescription }
            // A refused code stays in view of the camera; do not try it over and over.
            try? await Task.sleep(for: .seconds(3))
            pairing = false
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) { context.coordinator.found = found }
    func makeCoordinator() -> Reader { Reader(found) }
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Reader) { scanner.stopScanning() }

    @MainActor final class Reader: NSObject, DataScannerViewControllerDelegate {
        var found: (String) -> Void
        init(_ found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) { read(items) }
        func dataScanner(_ scanner: DataScannerViewController, didUpdate items: [RecognizedItem], allItems: [RecognizedItem]) { read(items) }

        private func read(_ items: [RecognizedItem]) {
            for case .barcode(let code) in items { if let text = code.payloadStringValue { found(text) } }
        }
    }
}
