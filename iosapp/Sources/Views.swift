import PhotosUI
import SwiftUI

struct RootView: View {
    @EnvironmentObject var store: Store
    @Environment(\.scenePhase) private var phase
    @State private var chats = false
    @State private var settings = false
    /// Which one shows where an iPad's window is too narrow for both.
    @State private var column = NavigationSplitViewColumn.detail

    var body: some View {
        Group {
            if Device.isPad {
                NavigationSplitView(preferredCompactColumn: $column) {
                    ChatList(beside: true, picked: { column = .detail }, openSettings: { settings = true })
                } detail: { NavigationStack { chat } }
            } else {
                NavigationStack { chat }
                    .sheet(isPresented: $chats) {
                        NavigationStack { ChatList(beside: false, picked: { chats = false }, openSettings: { settings = true }) }
                    }
            }
        }
        .sheet(isPresented: $settings) { SettingsView() }
        .task(id: phase) { if phase == .active, !ServerSettings.address.isEmpty { await store.refreshModels() } }
        .onAppear { if ServerSettings.address.isEmpty { settings = true } }
    }

    private var chat: some View {
        ChatView(openSettings: { settings = true })
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !Device.isPad {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Chats", systemImage: "sidebar.left") { chats = true }
                    }
                }
                // An iPad has its tabs in the middle.
                ToolbarItem(placement: Device.isPad ? .topBarLeading : .principal) { ModelMenu() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New chat", systemImage: "square.and.pencil") { store.newChat() }.keyboardShortcut("n")
                }
            }
    }
}

struct ModelMenu: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Menu {
            Picker("Model", selection: $store.model) {
                ForEach(store.models) { m in
                    if m.loaded { Label(m.id, systemImage: "bolt.fill").tag(m.id) } else { Text(m.id).tag(m.id) }
                }
            }
            if let efforts = store.chosen?.efforts, !efforts.isEmpty {
                Picker("Thinking", selection: $store.effort) {
                    Text("Default").tag("")
                    ForEach(efforts, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .pickerStyle(.menu)
            }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refreshModels() } }
        } label: {
            HStack(spacing: 4) {
                Text(store.model.isEmpty ? "No model" : store.model).font(.subheadline.weight(.semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel("Model: \(store.model)")
    }
}

struct ChatView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var voice: VoiceMode
    let openSettings: () -> Void

    var body: some View {
        let messages = store.conversation?.messages ?? []
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(messages) { m in
                    MessageView(message: m, last: m.id == messages.last?.id, live: store.answering == store.current && m.id == messages.last?.id)
                }
            }
            .padding(16)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .overlay { if messages.isEmpty { empty } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let ask = store.ask { PhoneAskCard(ask: ask) { store.decide($0) }.id(ask.id) }
                if voice.isOn("chat") {
                    VoiceBar(waiting: store.ask == nil ? nil : "Tap Approve or Refuse.").frame(maxWidth: .infinity).background(.bar)
                } else { Composer() }
            }
        }
        .sheet(item: Binding(get: { store.draft }, set: { if $0 == nil { store.closeDraft("The user closed it without sending.") } })) { draft in
            DraftSheet(draft: draft) { store.closeDraft($0) }.ignoresSafeArea().interactiveDismissDisabled()
        }
        // Another chat was opened, not one begun by talking.
        .onChange(of: store.current) { _, now in if voice.isOn("chat"), now == nil || store.answering != now { voice.stop() } }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            if let problem = store.modelsProblem {
                Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(.orange)
                Text(problem).multilineTextAlignment(.center)
                HStack {
                    Button("Try again") { Task { await store.refreshModels() } }
                    Button("Settings", action: openSettings)
                }
                .buttonStyle(.bordered)
            } else {
                Text("What are we working on?").font(.title3.weight(.semibold))
                Text("Chats go straight to your own model server.").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(32)
    }
}

struct MessageView: View {
    @EnvironmentObject var store: Store
    let message: Message
    let last: Bool
    let live: Bool
    @State private var showThinking = false

    var body: some View {
        if message.role == .user {
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(Array(message.images.enumerated()), id: \.offset) { _, data in
                    if let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 220, maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                if !message.text.isEmpty {
                    Text(message.text).textSelection(.enabled)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if !message.thinking.isEmpty {
                    DisclosureGroup(live && message.text.isEmpty ? "Thinking…" : "Thoughts", isExpanded: $showThinking) {
                        Text(message.thinking).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                    .font(.footnote).tint(.secondary)
                } else if live, message.text.isEmpty, message.rounds?.last?.calls.last?.result != nil || message.rounds == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(store.loadingModel ? "Loading the model, which can take a minute…" : "Waiting for the server…")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array((message.rounds ?? []).enumerated()), id: \.offset) { _, round in
                    if !round.text.isEmpty { MarkdownText(source: round.text) }
                    ForEach(Array(round.calls.enumerated()), id: \.offset) { _, call in LookupView(call: call, live: live) }
                }
                if !message.text.isEmpty { MarkdownText(source: message.text) }
                if let problem = message.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                if !live, last || !message.text.isEmpty {
                    HStack(spacing: 18) {
                        if !message.text.isEmpty {
                            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
                        }
                        if last { Button("Try again", systemImage: "arrow.clockwise") { store.retry() } }
                    }
                    .labelStyle(.iconOnly).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension ToolCall {
    /// What was done, in words.
    var title: String {
        switch name {
        case "web_search": return "Searched for “\(argument("query") ?? "")”"
        case "web_fetch": return "Read \(argument("url").flatMap { URL(string: $0)?.host() } ?? "a page")"
        case "calendar_list": return "Looked at your calendar"
        case "calendar_add": return "Add event “\(argument("title") ?? "")”"
        case "calendar_change": return "Change an event"
        case "calendar_delete": return "Delete an event"
        case "reminders_list": return "Looked at your reminders"
        case "reminder_add": return "Add reminder “\(argument("title") ?? "")”"
        case "reminder_change": return "Change a reminder"
        case "reminder_delete": return "Delete a reminder"
        case "timer_set": return "Set a timer"
        case "alarm_set": return "Set an alarm"
        case "alarms_list": return "Looked at your alarms"
        case "alarm_cancel": return "Cancel an alarm"
        case "email_draft": return "Write an email"
        case "text_draft": return "Write a text"
        default: return name
        }
    }
}

/// One use of a tool, which opens to show what the model was given.
struct LookupView: View {
    let call: ToolCall
    let live: Bool
    @State private var open = false

    private var failed: Bool { call.result?.hasPrefix("Error:") == true }

    private var icon: String {
        if failed { return "exclamationmark.triangle" }
        if call.result == PhoneTools.refused { return "hand.raised" }
        return PhoneTools.skill(of: call.name)?.icon ?? (call.name == "web_fetch" ? "doc.text" : "magnifyingglass")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 8) {
                if call.name == "web_fetch", let url = call.argument("url").flatMap(URL.init), ["http", "https"].contains(url.scheme) {
                    Link("Open the page", destination: url)
                }
                Text(call.result ?? "").foregroundStyle(.secondary).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        } label: {
            HStack(spacing: 8) {
                if call.result == nil, live { ProgressView().controlSize(.small) } else {
                    Image(systemName: icon)
                }
                Text(call.title).lineLimit(2).multilineTextAlignment(.leading)
            }
            .foregroundStyle(failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
        .font(.footnote).tint(.secondary)
    }
}

struct Composer: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var voice: VoiceMode
    @State private var text = ""
    @State private var picks: [PhotosPickerItem] = []
    @State private var images: [Data] = []
    @State private var note: String?
    @FocusState private var focused: Bool

    private var ready: Bool {
        store.answering == nil && !store.model.isEmpty
            && (!images.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note { Text(note).font(.footnote).foregroundStyle(.orange) }
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(images.enumerated()), id: \.offset) { i, data in
                            Image(uiImage: UIImage(data: data) ?? UIImage()).resizable().scaledToFill().frame(width: 60, height: 60)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(alignment: .topTrailing) {
                                    Button("Remove picture", systemImage: "xmark.circle.fill") { images.remove(at: i) }
                                        .labelStyle(.iconOnly).foregroundStyle(.white, .black.opacity(0.6)).padding(2)
                                }
                        }
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 10) {
                if store.chosen?.takesImages == true {
                    PhotosPicker(selection: $picks, maxSelectionCount: 4, matching: .images) {
                        Image(systemName: "photo").font(.title3).frame(width: 32, height: 36)
                    }
                    .accessibilityLabel("Add a picture")
                }
                MessageField(placeholder: "Message", text: $text, onPictures: paste).focused($focused)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                if store.answering != nil {
                    Button("Stop", systemImage: "stop.circle.fill") { store.stop() }.labelStyle(.iconOnly).font(.title)
                } else if text.isEmpty, images.isEmpty {
                    Button("Voice mode", systemImage: "mic.circle.fill") { talk() }.labelStyle(.iconOnly).font(.title).disabled(store.model.isEmpty)
                } else {
                    Button("Send", systemImage: "arrow.up.circle.fill") { send() }
                        .labelStyle(.iconOnly).font(.title).disabled(!ready).keyboardShortcut(.return)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .background(.bar)
        .onChange(of: picks) { _, new in
            guard !new.isEmpty else { return }
            picks = []
            Task {
                for pick in new {
                    if let data = try? await pick.loadTransferable(type: Data.self), let small = Self.shrink(data) { images.append(small) }
                }
            }
        }
        .onChange(of: store.model) {
            note = nil
            if store.chosen?.takesImages != true { images = [] }
        }
        .onChange(of: text) { note = nil }
    }

    private func send() {
        store.send(text.trimmingCharacters(in: .whitespacesAndNewlines), images: images)
        text = ""
        images = []
    }

    private func paste(_ pictures: [Data]) {
        guard store.chosen?.takesImages == true else {
            note = "This model can't read pictures. Choose another one at the top."
            return
        }
        images += pictures.compactMap(Self.shrink)
    }

    private func talk() {
        focused = false
        let store = store, voice = voice
        voice.start("chat", send: { store.say($0) }, cancel: { store.stop() }, said: { store.said })
        store.onReply = { voice.observe($0) }
    }

    /// A photo as sent: at most 1280 points a side, or it is megabytes over the tunnel.
    static func shrink(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let scale = min(1, 1280 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

struct ChatList: View {
    @EnvironmentObject var store: Store
    /// Beside the chat, and not over it.
    let beside: Bool
    let picked: () -> Void
    let openSettings: () -> Void

    var body: some View {
        List {
            ForEach(store.conversations.sorted { $0.updated > $1.updated }) { c in
                Button {
                    store.current = c.id
                    picked()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.title).lineLimit(1).foregroundStyle(.primary)
                        Text(c.updated, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .listRowBackground(beside && c.id == store.current ? Color.accent.opacity(0.13) : nil)
                .accessibilityAddTraits(beside && c.id == store.current ? .isSelected : [])
                .swipeActions { Button("Delete", role: .destructive) { store.delete(c.id) } }
            }
        }
        .overlay { if store.conversations.isEmpty { ContentUnavailableView("No chats yet", systemImage: "bubble.left") } }
        .navigationTitle("Chats").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Settings", systemImage: "gearshape") {
                    if beside { return openSettings() }
                    picked()
                    Task { try? await Task.sleep(for: .milliseconds(500)); openSettings() }
                }
            }
            if !beside { ToolbarItem(placement: .confirmationAction) { Button("Done") { picked() } } }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var address = ServerSettings.address
    @State private var key = ServerSettings.key
    @State private var result: String?
    @State private var worked = false
    @State private var testing = false
    @State private var speech = SpeechServer.address
    @State private var speechResult: String?
    @State private var speechWorked = false
    @State private var tavily = Keychain.tavily.value
    @State private var webResult: String?
    @State private var webWorked = false
    @State private var checkingWeb = false
    @AppStorage("speech-talk-over") private var talkOver = true
    @AppStorage("speech-language") private var language = "auto"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("your-name.a.pinggy.link", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Server address")
                    SecureField("API key", text: $key)
                } header: { Text("Model server") } footer: {
                    Text("The address of your tunnel or server, and the key it asks for. The key is kept in this \(Device.name)'s Keychain.")
                }
                Section {
                    Button(testing ? "Connecting…" : "Save and connect") { Task { await connect() } }
                        .disabled(testing || ServerSettings.base(address) == nil)
                    if let result {
                        Label(result, systemImage: worked ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(worked ? .green : .orange).font(.footnote)
                    }
                }
                Section {
                    SecureField("Tavily key", text: $tavily)
                    Button(checkingWeb ? "Checking…" : "Save key") { Task { await checkWeb() } }.disabled(checkingWeb)
                    if let webResult {
                        Label(webResult, systemImage: webWorked ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(webWorked ? .green : .orange).font(.footnote)
                    }
                } header: { Text("Web search") } footer: {
                    Text("With a key from [tavily.com](https://app.tavily.com), the models in Chat can search the web and read pages. Tavily gets the searches and the page addresses. Leave it empty to turn this off.")
                }
                PhoneSection()
                Section {
                    TextField("computer-name", text: $speech)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Speech server address")
                    Picker("Language", selection: $language) {
                        Text("Auto").tag("auto")
                        Text("English").tag("en")
                        Text("中文").tag("zh")
                    }
                    Toggle("Interrupt by talking", isOn: $talkOver)
                    Button("Save and check") { Task { await checkSpeech() } }
                        .disabled(SpeechServer.url(speech, "/") == nil)
                    if let speechResult {
                        Label(speechResult, systemImage: speechWorked ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(speechWorked ? .green : .orange).font(.footnote)
                    }
                } header: { Text("Voice mode") } footer: {
                    Text("The computer that runs SoloCoder's speech server, by its Tailscale name. It takes the API key above. Where people talk around you, turn off Interrupt by talking: then only the stop button interrupts.")
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func checkWeb() async {
        checkingWeb = true
        defer { checkingWeb = false }
        Keychain.tavily.value = tavily
        guard let web = WebTools.current() else { (webWorked, webResult) = (true, "Web search is off"); return }
        do {
            _ = try await web.search("weather today")
            (webWorked, webResult) = (true, "Web search is on")
        } catch { (webWorked, webResult) = (false, error.localizedDescription) }
    }

    private func checkSpeech() async {
        ServerSettings.key = key
        SpeechServer.address = speech
        let wrong = await SpeechServer.check(speech)
        speechWorked = wrong == nil
        speechResult = wrong ?? "Ready to talk"
    }

    private func connect() async {
        testing = true
        defer { testing = false }
        ServerSettings.address = address
        ServerSettings.key = key
        await store.refreshModels()
        worked = store.modelsProblem == nil
        result = store.modelsProblem ?? "Connected: \(store.models.count) models"
    }
}
