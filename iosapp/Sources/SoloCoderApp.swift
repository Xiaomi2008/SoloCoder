import SwiftUI

@main
struct SoloCoderApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var store = Store.shared
    @StateObject private var mac = MacStore.shared
    @StateObject private var voice = VoiceMode()
    @StateObject private var live = LiveTalk()
    @Environment(\.scenePhase) private var phase
    @AppStorage("tab") private var tab = "chat"

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                RootView().tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }.badge(store.ask == nil ? 0 : 1).tag("chat")
                MacView().tabItem { Label("My Mac", systemImage: "desktopcomputer") }.badge(mac.asks.count).tag("mac")
            }
            .environmentObject(store).environmentObject(mac).environmentObject(voice).environmentObject(live).tint(.accent)
            .fullScreenCover(isPresented: Binding(get: { live.phase != .off }, set: { if !$0 { live.stop() } })) { LiveScreen().environmentObject(live).environmentObject(store) }
            .alert("Live mode", isPresented: Binding(get: { live.phase == .off && live.problem != nil }, set: { if !$0 { live.problem = nil } })) {
                Button("OK") {}
            } message: { Text(live.problem ?? "") }
            .alert("Voice mode", isPresented: Binding(get: { voice.problem != nil }, set: { if !$0 { voice.problem = nil } })) {
                Button("OK") {}
            } message: { Text(voice.problem ?? "") }
            .onChange(of: tab) { old, _ in
                voice.stop()
                if old == "mac" { mac.lock() }
                openMac()
            }
            .onChange(of: voice.phase) { _, now in if now == .off { if live.phase == .off { store.onReply = nil }; mac.onReply = nil } }
            #if targetEnvironment(simulator)
            .task {  // no camera there to read the code with
                if let code = ProcessInfo.processInfo.environment["APP_PAIRING_LINK"].flatMap(PairingCode.init) { try? await mac.pair(code) }
            }
            #endif
            // The Mac works on without the phone, and tells it what it missed.
            .onChange(of: phase, initial: true) { _, now in
                if now == .active { mac.connect(); openMac() } else if now == .background { voice.stop(); live.stop(); mac.disconnect(); mac.lock() }
            }
        }
    }

    private func openMac() {
        if tab == "mac", phase == .active { Task { await mac.unlock() } }
    }
}

/// The same app on both; an iPad has room for a list beside what is open.
@MainActor
enum Device {
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad
    static let name = isPad ? "iPad" : "iPhone"
}

extension Color {
    /// The Mac app's violet.
    static let accent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 140 / 255, green: 128 / 255, blue: 1, alpha: 1)
        : UIColor(red: 97 / 255, green: 65 / 255, blue: 1, alpha: 1) })
}
extension ShapeStyle where Self == Color {
    static var accent: Color { Color.accent }
}
