import AppKit
import ScreenCaptureKit

/// The screen the person is on, once a second, for the live model to look at.
/// Without SoloCoder's own windows.
actor LiveEyes {
    /// The width it was tried with; the model cuts the picture down itself.
    private static let width = 1280.0

    static var allowed: Bool { CGPreflightScreenCaptureAccess() }
    static func ask() { CGRequestScreenCaptureAccess() }

    func picture() async -> String? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = content.windows
            .filter { $0.owningApplication?.processID == front && $0.windowLayer == 0 }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        let middle = window.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        guard let display = content.displays.first(where: { d in middle.map(d.frame.contains) ?? false })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let config = SCStreamConfiguration()
        config.width = Int(Self.width)
        config.height = Int(Self.width * display.frame.height / display.frame.width)
        config.showsCursor = true
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
        return NSBitmapImageRep(cgImage: image)
            .representation(using: .jpeg, properties: [.compressionFactor: 0.6])?.base64EncodedString()
    }
}
