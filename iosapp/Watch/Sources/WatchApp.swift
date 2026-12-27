import SwiftUI

@main
struct WatchApp: App {
    init() { PhoneLink.shared.start() }

    var body: some Scene {
        WindowGroup { HomeView().tint(.accent) }
    }
}

extension Color {
    /// The Mac app's violet, as it is on black.
    static let accent = Color(red: 140 / 255, green: 128 / 255, blue: 1)
}

struct HomeView: View {
    @StateObject private var model = PageModel(.home)
    @AppStorage("aloud") private var aloud = false
    @AppStorage("voice") private var voice = "watch"
    @Environment(\.scenePhase) private var phase
    @State private var path: [WatchRequest.Place] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                NavigationLink(value: WatchRequest.Place.chat(nil)) { Label("New chat", systemImage: "bubble.left.fill") }
                NavigationLink(value: WatchRequest.Place.job(nil)) { Label("New Mac job", systemImage: "hammer.fill") }
                if let problem = model.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                if let page = model.page {
                    Section("My Mac") {
                        if let note = page.macNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
                        ForEach(page.jobs) { row($0) }
                    }
                    if !page.chats.isEmpty { Section("Chats") { ForEach(page.chats) { row($0) } } }
                } else if model.problem == nil { ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear) }
                Section {
                    Toggle("Read answers aloud", isOn: $aloud).font(.footnote)
                    Picker("Voice", selection: $voice) {
                        Text("Apple Watch").tag("watch")
                        Text("Speech server").tag("server")
                    }
                    .pickerStyle(.navigationLink)
                }
            }
            .navigationTitle("SoloCoder")
            .navigationDestination(for: WatchRequest.Place.self) { ThreadView(place: $0) }
        }
        // Not while a chat is open over it.
        .task(id: phase == .active && path.isEmpty) { if phase == .active, path.isEmpty { await model.follow() } }
    }

    private func row(_ item: WatchPage.Item) -> some View {
        NavigationLink(value: item.place) {
            HStack {
                Text(item.title).lineLimit(2)
                Spacer(minLength: 4)
                if item.asking { Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityLabel("Asks you") }
                else if item.working { ProgressView().frame(width: 18, height: 18).accessibilityLabel("Working") }
            }
        }
    }
}
