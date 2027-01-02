import AppKit
import ScreenCaptureKit

/// Pictures of the screen the person is working on, without SoloCoder's own windows.
@MainActor
final class Eyes {
    private let own: Set<pid_t>
    private var content: SCShareableContent?
    private var contentAt = 0.0
    private var last: [UInt8] = []
    let film = Film()

    nonisolated init(without own: Set<pid_t>) { self.own = own }

    /// Waits up to `settle` seconds for the screen to stop changing, then takes it.
    /// The picture is square whatever the screen is: see `SIDE` in `openagent/pilot/hands.py`.
    /// With `film` the last second comes along as a clip, once there is one.
    func look(side: Int, settle: Double, film wanted: Bool = false) async throws -> [String: Any] {
        let start = ProcessInfo.processInfo.systemUptime
        var before = settle > 0 ? try await small() : []
        while ProcessInfo.processInfo.systemUptime - start < settle {
            try await Task.sleep(for: .milliseconds(70))
            let now = try await small()
            if Self.difference(before, now) < 0.004, ProcessInfo.processInfo.systemUptime - start > 0.12 { break }
            before = now
        }
        let (filter, display) = try await screen()
        let frame = display.frame
        let config = SCStreamConfiguration()
        // Not more than the screen has: the rest would be a black edge, and every point off.
        config.width = Int(min(2560, frame.width * Double(filter.pointPixelScale)))
        config.height = Int((Double(config.width) * frame.height / frame.width).rounded())
        config.showsCursor = true
        if wanted { await film.start(filter) }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let clip = wanted ? await film.clip() : nil
        guard let square = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Trouble.encoding }
        square.interpolationQuality = .high
        square.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let image = square.makeImage() else { throw Trouble.encoding }
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { throw Trouble.encoding }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw Trouble.encoding }
        let now = try await small()
        let changed = last.isEmpty ? 1 : Self.difference(last, now)
        last = now
        var seen: [String: Any] = ["jpeg": (data as Data).base64EncodedString(), "screen": [frame.minX, frame.minY, frame.width, frame.height],
                "changed": changed, "ms": Int((ProcessInfo.processInfo.systemUptime - start) * 1000)]
        seen["clip"] = clip?.base64EncodedString()
        return seen
    }

    func roll() async throws { await film.start(try await screen().0) }

    enum Trouble: LocalizedError {
        case encoding, noScreen
        var errorDescription: String? { self == .encoding ? "could not make a picture of the screen" : "no screen to look at" }
    }

    /// The share of the picture that is different.
    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        return Double(zip(a, b).filter { abs(Int($0) - Int($1)) > 10 }.count) / Double(a.count)
    }

    private func small() async throws -> [UInt8] {
        let (filter, display) = try await screen()
        let config = SCStreamConfiguration()
        config.width = 320
        config.height = Int(320 * display.frame.height / display.frame.width)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
                .map { $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) }
        }
        return drawn == nil ? [] : pixels
    }

    private func screen() async throws -> (SCContentFilter, SCDisplay) {
        let now = ProcessInfo.processInfo.systemUptime
        if content == nil || now - contentAt > 1 {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            contentAt = now
        }
        guard let content else { throw Trouble.noScreen }
        // The screen with the window in front, else the main one.
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = content.windows.filter { $0.owningApplication?.processID == front && $0.windowLayer == 0 }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        let middle = window.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        guard let display = content.displays.first(where: { d in middle.map(d.frame.contains) ?? false })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { throw Trouble.noScreen }
        let hidden = content.applications.filter { own.contains($0.processID) }
        return (SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: []), display)
    }
}
