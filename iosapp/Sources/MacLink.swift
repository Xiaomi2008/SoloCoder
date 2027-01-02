import CryptoKit
import Foundation
import Network
import Security

/// A Mac this phone is paired with. The key is made while pairing and stays in the Keychain.
struct PairedMac: Codable, Equatable, Sendable, Identifiable {
    var host: String
    var port: UInt16
    var name: String
    var device: String
    var key: Data
    /// What the person calls it, on this phone only.
    var nickname: String?

    var title: String { nickname ?? name }

    /// The same when that Mac is paired again, unlike `device`.
    var id: String { "\(host):\(port)" }

    private static var item: [CFString: Any] { [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "dev.solocoder.ios.mac",
        kSecAttrAccount: "paired-mac",
    ] }

    /// The watch asks while the phone is locked in a pocket.
    private static var access: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }

    /// Every paired Mac, the one in use first.
    static func load() -> [PairedMac] {
        var found: CFTypeRef?
        var query = item
        query[kSecReturnData] = true
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return [] }
        // Pairings made before the watch app could be read only while the phone was unlocked.
        SecItemUpdate(item as CFDictionary, [kSecAttrAccessible: access] as CFDictionary)
        if let macs = try? JSONDecoder().decode([PairedMac].self, from: data) { return macs }
        // Kept by a version that knew only one Mac.
        return (try? JSONDecoder().decode(PairedMac.self, from: data)).map { [$0] } ?? []
    }

    static func save(_ macs: [PairedMac]) {
        SecItemDelete(item as CFDictionary)
        guard !macs.isEmpty, let data = try? JSONEncoder().encode(macs) else { return }
        var new = item
        new[kSecValueData] = data
        new[kSecAttrAccessible] = access
        SecItemAdd(new as CFDictionary, nil)
    }
}

/// What the QR code on the Mac says.
struct PairingCode: Equatable, Sendable {
    var host: String, port: UInt16, code: Data, name: String

    init?(_ text: String) {
        guard let parts = URLComponents(string: text), parts.scheme == "solocoder", parts.host == "pair" else { return nil }
        // Python writes a space as "+".
        let items = Dictionary((parts.percentEncodedQueryItems ?? []).map {
            ($0.name, ($0.value ?? "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "")
        }) { $1 }
        var base64 = (items["c"] ?? "").replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let host = items["h"], Self.trusted(host), let port = UInt16(items["p"] ?? ""),
              let code = Data(base64Encoded: base64), code.count == 32 else { return nil }
        (self.host, self.port, self.code, name) = (host, port, code, items["n"] ?? "Mac")
    }

    /// Only an address inside Tailscale: it is Tailscale that encrypts the connection.
    static func trusted(_ host: String) -> Bool {
        #if targetEnvironment(simulator)
        if host == "127.0.0.1" { return true }
        #endif
        guard let ip = IPv4Address(host) else { return false }
        return ip.rawValue[0] == 100 && (64...127).contains(ip.rawValue[1])
    }
}

/// The Mac's side of this is `openagent/service/remote.py`.
enum Proof {
    static func make(_ key: Data, _ parts: String...) -> String {
        var message = Data()
        for part in parts {
            withUnsafeBytes(of: UInt32(part.utf8.count).bigEndian) { message.append(contentsOf: $0) }
            message.append(contentsOf: part.utf8)
        }
        return hex(Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))))
    }

    static func deviceKey(code: Data, server: String, client: String) -> Data {
        let text = make(code, "device-key", server, client)
        return Data(stride(from: 0, to: text.count, by: 2).map { i in
            UInt8(text.dropFirst(i).prefix(2), radix: 16)!
        })
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func nonce() -> String {
        var random = SystemRandomNumberGenerator()
        return hex(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) }))
    }

    static func same(_ a: String, _ b: String) -> Bool {
        a.utf8.count == b.utf8.count && zip(a.utf8, b.utf8).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

enum MacError: LocalizedError, Equatable {
    case unreachable, notPaired, codeExpired, impostor, lost, said(String)

    var errorDescription: String? {
        switch self {
        case .unreachable: "Can't reach your Mac. Check that Tailscale is on, on both this device and the Mac, and that SoloCoder is open there."
        case .notPaired: "The Mac no longer knows this device. Pair it again."
        case .codeExpired: "That code has been used or is too old. Make a new one on the Mac."
        case .impostor: "What answered is not the Mac this device was paired with."
        case .lost: "The connection to the Mac was lost."
        case .said(let why): why
        }
    }
}

typealias JSON = [String: Any]

/// Parsed JSON is values only, and nobody changes it once parsed.
private struct Parsed: @unchecked Sendable { let json: JSON }

/// One connection to the Mac: lines of JSON, answers matched to calls, the rest handed on.
@MainActor
final class MacLink {
    /// Events and news of the runs: the method, and its params.
    var received: (String, JSON) -> Void = { _, _ in }
    var ended: () -> Void = {}

    private let connection: NWConnection
    private var buffer = Data()
    private var lines: [JSON] = []
    private var reader: CheckedContinuation<Parsed, Error>?
    private var calls: [String: CheckedContinuation<Parsed, Error>] = [:]
    private var next = 0
    private var ready = false
    private var closed = false

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp))
    }

    // MARK: Opening

    static func pair(_ code: PairingCode, as name: String) async throws -> PairedMac {
        let link = MacLink(host: code.host, port: code.port)
        defer { link.close() }
        let server = try await link.greeting(), client = Proof.nonce()
        let answer = try await link.introduce([
            "nonce": client, "name": name, "proof": Proof.make(code.code, "pair", server, client, name),
        ])
        let key = Proof.deviceKey(code: code.code, server: server, client: client)
        let device = answer["device"] as? String ?? ""
        try check(answer, key: key, server: server, client: client, device: device)
        return PairedMac(host: code.host, port: code.port, name: answer["mac"] as? String ?? code.name, device: device, key: key)
    }

    static func open(_ mac: PairedMac) async throws -> MacLink {
        let link = MacLink(host: mac.host, port: mac.port)
        do {
            let server = try await link.greeting(), client = Proof.nonce()
            let answer = try await link.introduce([
                "nonce": client, "device": mac.device, "proof": Proof.make(mac.key, "phone", server, client, mac.device),
            ])
            try check(answer, key: mac.key, server: server, client: client, device: mac.device)
            link.ready = true
            return link
        } catch {
            link.close()
            throw error
        }
    }

    private static func check(_ answer: JSON, key: Data, server: String, client: String, device: String) throws {
        guard let proof = answer["proof"] as? String, !device.isEmpty,
              Proof.same(proof, Proof.make(key, "mac", client, server, device)) else { throw MacError.impostor }
    }

    private func greeting() async throws -> String {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                // "Waiting" is no route yet: say so now rather than hang.
                case .failed, .waiting, .cancelled: self?.fail()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        receive()
        let deadline = Task { [weak self] in
            try await Task.sleep(for: .seconds(12))
            if self?.ready == false { self?.fail() }
        }
        _ = deadline
        let hello = try await line()
        guard hello["server"] as? String == "solocoder-remote", let nonce = hello["nonce"] as? String, nonce.count >= 32 else {
            throw MacError.impostor
        }
        return nonce
    }

    private func introduce(_ hello: JSON) async throws -> JSON {
        write(hello)
        let answer = try await line()
        switch answer["error"] as? String {
        case nil: return answer
        case "pairing_expired": throw MacError.codeExpired
        default: throw MacError.notPaired
        }
    }

    private func line() async throws -> JSON {
        if !lines.isEmpty { return lines.removeFirst() }
        if closed { throw MacError.unreachable }
        return try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Parsed, Error>) in reader = waiting }.json
    }

    // MARK: Calling

    func call(_ method: String, _ params: JSON = [:], seconds: Double = 30) async throws -> JSON {
        guard !closed else { throw MacError.lost }
        next += 1
        let id = String(next)
        let deadline = Task { [weak self] in
            try await Task.sleep(for: .seconds(seconds))
            // Silent this long, the connection is dead whatever TCP thinks.
            if self?.calls[id] != nil { self?.fail() }
        }
        defer { deadline.cancel() }
        return try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Parsed, Error>) in
            calls[id] = waiting
            write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        }.json
    }

    func close() { fail() }

    private func write(_ message: JSON) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { MainActor.assumeIsolated { self?.fail() } }
        })
    }

    private func fail() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        reader?.resume(throwing: MacError.unreachable)
        reader = nil
        let waiting = calls
        calls = [:]
        for call in waiting.values { call.resume(throwing: MacError.lost) }
        if ready { ended() }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data { self.take(data) }
                if done || error != nil { self.fail() } else { self.receive() }
            }
        }
    }

    private func take(_ data: Data) {
        let searched = buffer.count
        buffer.append(data)
        var start = buffer.startIndex, from = buffer.startIndex + searched
        while let end = buffer[from...].firstIndex(of: 0x0A) {
            if let message = try? JSONSerialization.jsonObject(with: buffer[start..<end]) as? JSON { hand(message) }
            start = buffer.index(after: end)
            from = start
        }
        buffer = Data(buffer[start...])
        if buffer.count > 16 * 1024 * 1024 { fail() }
    }

    private func hand(_ message: JSON) {
        if !ready, message["jsonrpc"] == nil {
            if let reader { self.reader = nil; reader.resume(returning: Parsed(json: message)) } else { lines.append(message) }
        } else if let method = message["method"] as? String {
            received(method, message["params"] as? JSON ?? [:])
        } else if let id = message["id"] as? String, let call = calls.removeValue(forKey: id) {
            if let error = message["error"] as? JSON {
                call.resume(throwing: MacError.said(error["message"] as? String ?? "The Mac refused that."))
            } else {
                call.resume(returning: Parsed(json: message["result"] as? JSON ?? [:]))
            }
        }
    }
}
