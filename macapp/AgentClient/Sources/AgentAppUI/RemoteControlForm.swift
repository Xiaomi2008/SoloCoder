import AgentAppCore
import AgentClient
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Remote control from a paired iPhone: the switch, the folders it may work in,
/// and the phones. The service keeps all of it; this view draws its answer.
struct RemoteControlForm: View {
    @EnvironmentObject var model: AppModel
    @State private var error: String?
    /// The pairing on screen, and how many phones there were before it.
    @State private var code: (link: String, phones: Int)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Let a paired iPhone work on this Mac", isOn: Binding(
                get: { model.remote?.enabled ?? false },
                set: { on in change { try await $0.configureRemote(enabled: on) } }
            ))
            .disabled(model.remote == nil)

            if let remote = model.remote, remote.enabled {
                if let problem = remote.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(Theme.warning)
                }
                folders(remote)
                phones(remote)
            }
            if let error {
                Text(error).font(.caption2).foregroundStyle(Theme.danger)
            }
            Text(
                "Off by default. Needs Tailscale on this Mac and the iPhone, signed in to the same account. "
                    + "The phone can start work only in the folders above, and asks you before every edit and "
                    + "command, unless you approve a whole job or turn on Auto-approve there. A command can reach other files on this Mac. "
                    + "SoloCoder must stay open; the Mac is kept awake while this is on."
            )
            .font(.caption2)
            .foregroundStyle(Theme.faint)
        }
        .task {
            // Phones come and go on their own; look while Settings is open.
            while !Task.isCancelled {
                await model.remote()
                if let code, let now = model.remote?.devices.count, now > code.phones { self.code = nil }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func folders(_ remote: RemoteStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Folders the phone may work in").font(.caption).foregroundStyle(Theme.muted)
            ForEach(remote.folders, id: \.self) { folder in
                HStack {
                    Text(folder).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Remove") {
                        change { try await $0.configureRemote(folders: remote.folders.filter { $0 != folder }) }
                    }
                    .buttonStyle(.link).font(.caption)
                    .help("Work the phone has going in this folder stops")
                }
            }
            Button("Add folder…") { addFolder(remote) }.buttonStyle(.bordered)
        }
    }

    private func phones(_ remote: RemoteStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paired phones").font(.caption).foregroundStyle(Theme.muted)
            ForEach(remote.devices) { phone in
                HStack(spacing: 6) {
                    Circle().fill(phone.connected ? Theme.success : Theme.faint).frame(width: 7, height: 7)
                    Text(phone.name).font(.callout)
                    Text(phone.working ? "working" : phone.connected ? "connected" : "not connected")
                        .font(.caption2).foregroundStyle(Theme.faint)
                    if phone.autoApprove == true {
                        Label("auto-approve", systemImage: "bolt.fill").font(.caption2).foregroundStyle(Theme.warning)
                            .help("Its jobs edit files and run commands without asking, but for most that are hard to undo")
                        Button("Turn off") { change { try await $0.configureRemote(askAgain: phone.id) } }
                            .buttonStyle(.link).font(.caption)
                    }
                    Spacer()
                    Button("Unpair") { change { try await $0.unpairRemote(phone.id) } }
                        .buttonStyle(.link).font(.caption)
                        .help("Stops its work, and it cannot connect again without a new code")
                }
            }
            if let code, let picture = Self.qr(code.link) {
                HStack(alignment: .top, spacing: 14) {
                    Image(nsImage: picture).interpolation(.none).resizable().frame(width: 180, height: 180)
                        .accessibilityLabel("Pairing code")
                    VStack(alignment: .leading, spacing: 8) {
                        Text("On the iPhone, open SoloCoder, go to My Mac, and scan this.").font(.callout)
                        Text("It works once, for 5 minutes. Anyone who scans it can control SoloCoder here, so do not share a picture of it.")
                            .font(.caption2).foregroundStyle(Theme.faint)
                        Button("Hide") { self.code = nil }.buttonStyle(.bordered)
                    }
                }
            } else {
                Button("Pair an iPhone…") {
                    Task {
                        let answer = await model.pairPhone()
                        error = answer.error
                        code = answer.link.map { ($0, remote.devices.count) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!remote.listening || remote.folders.isEmpty)
                if remote.folders.isEmpty {
                    Text("Add a folder first.").font(.caption2).foregroundStyle(Theme.faint)
                }
            }
        }
    }

    private func change(_ call: @escaping @MainActor (AgentServiceClient) async throws -> RemoteStatus) {
        code = nil
        Task { error = await model.remote(call) }
    }

    private func addFolder(_ remote: RemoteStatus) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "The iPhone will be able to start work in this folder."
        guard panel.runModal() == .OK else { return }
        change { [folders = remote.folders + panel.urls.map(\.path)] in try await $0.configureRemote(folders: folders) }
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        // A white border: a scanner needs it, and a dark window has none.
        guard let code = filter.outputImage else { return nil }
        let framed = code.composited(over: CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -3, dy: -3)))
        let image = NSImage(size: framed.extent.size)
        image.addRepresentation(NSCIImageRep(ciImage: framed))
        return image
    }
}
