#if targetEnvironment(simulator)
import Foundation
import Network

/// The iPhone simulator of Xcode 27 has no `appconduitd`, and without it Apple's connection
/// between watch and iPhone never starts. For tests, the same messages go through this machine.
enum SimulatorWire {
    private static let port = NWEndpoint.Port(rawValue: 47899)!
    nonisolated(unsafe) private static var listener: NWListener?

    /// The iPhone's end.
    static func serve(_ reply: @escaping @Sendable (Data) async -> Data) {
        let with = NWParameters.tcp
        with.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        with.allowLocalEndpointReuse = true
        listener = try? NWListener(using: with)
        listener?.newConnectionHandler = { c in
            c.start(queue: .global())
            Task { if let asked = try? await all(c) { c.send(content: await reply(asked), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in }) } }
        }
        listener?.start(queue: .global())
    }

    /// The watch's end.
    static func ask(_ data: Data) async throws -> Data {
        let c = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { c.cancel() }
        c.start(queue: .global())
        c.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        return try await all(c)
    }

    private static func all(_ c: NWConnection) async throws -> Data {
        var out = Data()
        while true {
            let (data, done): (Data?, Bool) = try await withCheckedThrowingContinuation { waiting in
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, done, error in
                    if let error { waiting.resume(throwing: error) } else { waiting.resume(returning: (data, done)) }
                }
            }
            if let data { out += data }
            if done { return out }
        }
    }
}
#endif
