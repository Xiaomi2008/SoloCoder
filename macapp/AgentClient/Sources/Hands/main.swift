import AppKit

// The computer's hands for pilot mode (`openagent/pilot`): one JSON request a line on
// stdin, one JSON answer a line on stdout. Its own process, started by the agent service,
// so that nothing the model is doing holds up the app, and macOS counts its Accessibility
// and Screen Recording as SoloCoder's.
//
//   {"id":1,"do":"look"}  ->  {"id":1,"ok":true,"jpeg":"…"}
//   and by itself: {"event":"stop"} (Esc twice), {"event":"takeover"} (the person's own input)

setbuf(stdout, nil)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let hands = Hands()

let reader = Thread {
    while let line = readLine() {
        guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        // One at a time, in order: a click must not overtake the move before it.
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            var answer = await hands.perform(request)
            answer["id"] = request["id"] ?? NSNull()
            Hands.write(answer)
            done.signal()
        }
        done.wait()
    }
    // The service has gone: no key may stay down.
    DispatchQueue.main.async { MainActor.assumeIsolated { Input.letGo() }; exit(0) }
}
reader.stackSize = 1 << 20
reader.start()
signal(SIGTERM, SIG_IGN)
let ending = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
ending.setEventHandler { MainActor.assumeIsolated { Input.letGo() }; exit(0) }
ending.resume()
app.run()
