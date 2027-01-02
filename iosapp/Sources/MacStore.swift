import LocalAuthentication
import SwiftUI

/// The paired Mac in use: the connection, its jobs, and what waits for an answer.
@MainActor
final class MacStore: ObservableObject {
    static let shared = MacStore()

    enum Status: Equatable { case unpaired, connecting, connected, failed(String) }

    struct Run: Identifiable, Equatable {
        let id: String, session: String, prompt: String, folder: String, model: String
        let ended: String?
        /// Its edits and commands were approved as a whole.
        var trusted = false
        var working: Bool { ended == nil }
    }
    struct Saved: Identifiable, Equatable { let id: String, title: String, updated: Date }
    struct MacModel: Identifiable, Equatable { let id: String, name: String, provider: String, efforts: [String], pictures: Bool }

    /// Every paired Mac, the one in use first. Only that one is connected.
    @Published private(set) var macs: [PairedMac]
    var mac: PairedMac? { macs.first }
    @Published private(set) var status: Status
    @Published private(set) var folders: [String] = []
    @Published private(set) var runs: [Run] = []
    @Published private(set) var asks: [Ask] = []
    @Published private(set) var saved: [Saved] = []
    @Published private(set) var models: [MacModel] = []
    @Published private(set) var jobs: [String: Job] = [:]
    /// The Mac does not ask about most edits and commands. Nil: SoloCoder there is too old for it.
    @Published private(set) var auto: Bool?
    @Published var problem: String?
    /// The Mac's tab is covered until the person is checked, each time it is opened. The watch has its own check.
    @Published private(set) var locked = true
    @Published private(set) var unlocking = false
    /// Once by itself each time: who cancels is not asked over and over.
    private var offered = false
    /// Empty is the Mac's own choice.
    @Published var model: String { didSet { UserDefaults.standard.set(model, forKey: choice("model")) } }
    @Published var folder: String { didSet { UserDefaults.standard.set(folder, forKey: choice("folder")) } }

    /// Voice mode follows this session's runs, and has their answers read aloud.
    var onReply: ((SpokenReply) -> Void)?
    var spokenSession: String?

    private var link: MacLink?
    private var loop: Task<Void, Never>?
    /// What is being sent with pictures, for the job to show once its run is known.
    private var outgoing: (text: String, pictures: [Data])?
    /// Asks for the person. Replaced in tests.
    var confirm: (String) async -> Bool = MacStore.face

    init(macs: [PairedMac] = PairedMac.load()) {
        self.macs = macs
        status = macs.isEmpty ? .unpaired : .connecting
        (model, folder) = ("", "")
        // The second is from a version that knew only one Mac.
        let kept = UserDefaults.standard
        model = kept.string(forKey: choice("model")) ?? kept.string(forKey: "mac-model") ?? ""
        folder = kept.string(forKey: choice("folder")) ?? kept.string(forKey: "mac-folder") ?? ""
    }

    convenience init(mac: PairedMac?) { self.init(macs: mac.map { [$0] } ?? []) }

    /// Each Mac has its own models and folders.
    private func choice(_ what: String) -> String { "mac-\(what)" + (mac.map { " " + $0.id } ?? "") }

    // MARK: Connection

    func pair(_ code: PairingCode) async throws {
        var paired = try await MacLink.pair(code, as: UIDevice.current.name)
        paired.nickname = macs.first { $0.id == paired.id }?.nickname
        use([paired] + macs.filter { $0.id != paired.id })
        locked = false  // whoever scans the code has the Mac before them
        connect()
    }

    /// Work on the Mac that is left goes on, and waits there with what it asks.
    func change(to id: String) {
        guard id != mac?.id, let next = macs.first(where: { $0.id == id }) else { return }
        use([next] + macs.filter { $0.id != id })
        connect()
    }

    /// The Mac in use, and only here. With nothing, it has its own name again.
    func rename(to name: String) {
        guard !macs.isEmpty else { return }
        let name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        macs[0].nickname = name.isEmpty || name == macs[0].name ? nil : String(name.prefix(60))
        PairedMac.save(macs)
    }

    /// The phone's side, for the Mac in use. The Mac keeps its own list, in Settings.
    func forget() {
        use(Array(macs.dropFirst()))
        connect()
    }

    /// Nothing of one Mac may be taken for another's.
    private func use(_ macs: [PairedMac]) {
        disconnect()
        PairedMac.save(macs)
        self.macs = macs
        (folders, runs, asks, saved, models, jobs) = ([], [], [], [], [], [:])
        (auto, problem, outgoing, onReply, spokenSession) = (nil, nil, nil, nil, nil)
        model = UserDefaults.standard.string(forKey: choice("model")) ?? ""
        folder = UserDefaults.standard.string(forKey: choice("folder")) ?? ""
        status = macs.isEmpty ? .unpaired : .connecting
    }

    func lock() { (locked, offered) = (true, false) }

    /// `asked`: the person tapped the button.
    func unlock(asked: Bool = false) async {
        guard mac != nil, locked, !unlocking, asked || !offered else { return }
        (unlocking, offered) = (true, true)
        if await confirm("Open your Mac's jobs and chats") { locked = false }
        unlocking = false
    }

    /// Connects, and again after a loss, until `disconnect`.
    func connect() {
        guard let mac, loop == nil else { return }
        status = .connecting
        loop = Task { [weak self] in
            var wait = 1.0
            while !Task.isCancelled {
                do {
                    let link = try await MacLink.open(mac)
                    guard let self, !Task.isCancelled else { link.close(); return }
                    wait = 1
                    try await self.use(link)
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.link = nil
                    self.status = .failed(error.localizedDescription)
                    if error as? MacError == .notPaired || error as? MacError == .impostor { self.loop = nil; return }
                }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, 15)
            }
        }
    }

    func disconnect() {
        loop?.cancel()
        loop = nil
        link?.close()
        link = nil
    }

    func retry() {
        disconnect()
        connect()
    }

    /// Returns by throwing, when the connection ends.
    private func use(_ link: MacLink) async throws {
        self.link = link
        link.received = { [weak self, weak link] method, params in
            guard let self, let link, self.link === link else { return }
            self.received(method, params)
        }
        take(try await call("remote.state"))
        status = .connected
        for (session, job) in jobs { await rejoin(session, job) }
        await refresh()
        while true {
            try await Task.sleep(for: .seconds(15))
            _ = try await link.call("ping", seconds: 10)
        }
    }

    private func call(_ method: String, _ params: JSON = [:]) async throws -> JSON {
        guard let link else { throw MacError.lost }
        let answer = try await link.call(method, params)
        // Another Mac may have been chosen meanwhile.
        guard self.link === link else { throw MacError.lost }
        return answer
    }

    private func received(_ method: String, _ params: JSON) {
        if method == "remote.state" { take(params) }
        guard method == "event", let run = params["run_id"] as? String,
              let session = runs.first(where: { $0.id == run })?.session else { return }
        let before = jobs[session]?.seen[run]
        jobs[session]?.apply(params)
        guard session == spokenSession, jobs[session]?.seen[run] != before, let reply = SpokenReply(params) else { return }
        onReply?(reply)
    }

    private func take(_ state: JSON) {
        folders = state["folders"] as? [String] ?? []
        auto = state["auto_approve"] as? Bool
        if !folders.contains(folder) { folder = folders.first ?? "" }
        let known = Set(runs.map(\.id))
        runs = (state["runs"] as? [JSON] ?? []).compactMap { r in
            guard let id = r["run_id"] as? String, let session = r["session_id"] as? String, !session.isEmpty else { return nil }
            return Run(id: id, session: session, prompt: r["prompt"] as? String ?? "", folder: r["working_dir"] as? String ?? "",
                       model: r["model"] as? String ?? "", ended: r["ended"] as? String, trusted: r["trusted"] as? Bool ?? false)
        }
        asks = (state["asking"] as? [JSON] ?? []).compactMap(Ask.init)
        // The Mac starts runs too: it calls the agent back when a background task ends.
        for run in runs where run.working && !known.contains(run.id) && jobs[run.session]?.seen[run.id] == nil && jobs[run.session] != nil {
            Task { await follow(run) }
        }
        if known.count != runs.count || !runs.contains(where: \.working) { Task { await refresh() } }
    }

    func refresh() async {
        if let list = try? await call("session.list")["sessions"] as? [JSON] {
            saved = list.compactMap { s in
                guard let id = s["session_id"] as? String else { return nil }
                return Saved(id: id, title: s["title"] as? String ?? "Untitled", updated: Date(timeIntervalSince1970: s["updated_at"] as? Double ?? 0))
            }
        }
        if models.isEmpty, let list = try? await call("model.list", ["discover": true])["models"] as? [JSON] {
            models = list.compactMap { m in
                guard let name = m["model"] as? String, let provider = m["provider"] as? String else { return nil }
                let caps = m["caps"] as? JSON ?? [:]
                return MacModel(id: provider + "/" + name, name: m["label"] as? String ?? name, provider: m["provider_label"] as? String ?? provider,
                                efforts: caps["reasoning_efforts"] as? [String] ?? [], pictures: caps["vision"] as? Bool ?? false)
            }
            if !models.contains(where: { $0.id == model }) { model = "" }
        }
    }

    // MARK: Jobs

    func working(_ session: String?) -> Run? { runs.last { $0.session == session && $0.working } }

    func title(_ session: String) -> String {
        let prompt = runs.first { $0.session == session && !$0.prompt.isEmpty }?.prompt
        return saved.first { $0.id == session }?.title ?? prompt ?? "Job"
    }

    /// Load what the Mac saved, then follow the run on it, if there is one.
    func open(_ session: String) async {
        // One with a run going is up to date; another may have gone on, on the Mac.
        guard jobs[session] == nil || working(session) == nil else { return }
        do {
            // Saved when a run ends: a running one is not in there yet.
            let running = working(session)
            var job = Job()
            do {
                let chat = try await call("session.load", ["session_id": session])
                job = Job(messages: chat["messages"] as? [JSON] ?? [], leftOut: chat["left_out"] as? Int ?? 0)
            } catch MacError.said where running != nil {}  // its first run: nothing saved yet
            jobs[session] = job
            if let running { await follow(running) }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func follow(_ run: Run) async {
        if jobs[run.session]?.seen[run.id] == nil {
            if let sent = outgoing, sent.text == run.prompt {
                outgoing = nil
                jobs[run.session]?.say(sent.text, pictures: sent.pictures)
            } else if !run.prompt.isEmpty { jobs[run.session]?.say(run.prompt) }
        }
        let after = jobs[run.session]?.seen[run.id] ?? 0
        jobs[run.session]?.seen[run.id] = after
        do {
            let answer = try await call("remote.follow", ["run_id": run.id, "after": after])
            if answer["missed"] as? Int ?? 0 > 0 { jobs[run.session]?.note("Some earlier steps are not shown.") }
        } catch MacError.said(let why) {
            jobs[run.session]?.note(why)
        } catch {}  // lost again: the next connection follows it
    }

    private func rejoin(_ session: String, _ job: Job) async {
        let kept = runs.filter { $0.session == session }
        if Set(job.seen.keys).isSubset(of: Set(kept.map(\.id))) {
            for run in kept where run.working || job.seen[run.id] != nil { await follow(run) }
        } else {
            // SoloCoder was restarted on the Mac, and its runs went with it.
            jobs[session] = nil
            await open(session)
        }
    }

    /// A new request, or a word to the run that is going. Returns the session.
    func send(_ text: String, to session: String?, images: [Data] = [], spoken: Bool = false) async -> String? {
        do { return try await submit(text, to: session, images: images, spoken: spoken, aloud: false) } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// The same, for something said. A run that was talked over takes a moment to
    /// end, and until then the Mac takes neither a word to it nor a new one.
    func say(_ text: String, to session: String?) async -> String? {
        for tries in 0... {
            do { return try await submit(text, to: session, images: [], spoken: true) } catch {
                if tries == 12 || status != .connected || onReply == nil { problem = error.localizedDescription; return nil }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return nil
    }

    /// Lately said in a session, the latest first.
    func said(in session: String?) -> [String] {
        (session.flatMap { jobs[$0]?.steps } ?? []).reversed().filter { $0.kind == .user || $0.kind == .text }.prefix(8).map(\.text)
    }

    /// `aloud`: this phone reads the answer.
    private func submit(_ text: String, to session: String?, images: [Data], spoken: Bool = false, aloud: Bool = true) async throws -> String? {
        if let run = working(session) {
            let answer = try await call("run.steer", ["run_id": run.id, "text": text, "images": images.map { $0.base64EncodedString() }])
            if answer["accepted"] as? Bool == true {
                if !images.isEmpty, let id = answer["steer_id"] as? String { jobs[run.session]?.steered[id] = images }
                return run.session
            }
            throw MacError.said("It was just finishing. Send that again.")
        }
        // A run needs words. These are the Mac app's, for a picture without any.
        let text = text.isEmpty && !images.isEmpty ? "What is in this image?" : text
        var params: JSON = ["prompt": text, "working_dir": folder]
        if let session { params["session_id"] = session }
        if !model.isEmpty { params["model"] = model }
        if spoken { params["voice"] = true }
        if !images.isEmpty {
            params["images"] = images.map { $0.base64EncodedString() }
            outgoing = (text, images)
        }
        defer { outgoing = nil }
        let answer = try await call("run.start", params)
        guard let id = answer["run_id"] as? String, let new = answer["session_id"] as? String else { return nil }
        if jobs[new] == nil { jobs[new] = Job() }
        if spoken, aloud { spokenSession = new }
        // Its state may have come before this answer, and been followed already.
        if jobs[new]?.seen[id] == nil {
            await follow(Run(id: id, session: new, prompt: text, folder: folder, model: model, ended: nil))
        }
        return new
    }

    func stop(_ session: String) async {
        guard let run = working(session) else { return }
        do { _ = try await call("run.cancel", ["run_id": run.id]) } catch { problem = error.localizedDescription }
    }

    /// `job`: yes to this and to the job's other edits and commands, but for those the Mac still asks about.
    /// `checked`: the watch has made sure of the person already.
    func answer(_ ask: Ask, _ granted: Bool, job: Bool = false, checked: Bool = false) async {
        if granted, !checked, ask.needsFace || job, !(await confirm(job ? "Let this job edit files and run commands without asking" : ask.title)) { return }
        do {
            _ = try await call("permission.respond", ["request_id": ask.id, "granted": granted, "scope": job ? "job" : "once"])
        } catch { problem = error.localizedDescription }
    }

    /// For every job of this phone, until it is turned off.
    func setAuto(_ on: Bool) async {
        if on, !(await confirm("Let every job from this \(Device.name) edit files and run commands without asking")) { return }
        do { auto = try await call("remote.auto_approve", ["on": on])["on"] as? Bool } catch { problem = error.localizedDescription }
    }

    private static func face(_ why: String) async -> Bool {
        // Face ID, or the phone's passcode. With neither set, nothing can be approved.
        (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why)) ?? false
    }
}
