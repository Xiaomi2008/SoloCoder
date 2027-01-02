import AppKit
import AVFoundation
import ScreenCaptureKit
import VideoToolbox

/// The last second of the screen, for a game: one picture does not say which way a thing moves.
///
/// Four pictures a second are kept in memory and the oldest dropped. Asked for, they become
/// a small H.264 clip, which touches the disk only for as long as it takes to write and read it.
@MainActor
final class Film: NSObject, SCStreamOutput, SCStreamDelegate {
    nonisolated static let rate = 4
    nonisolated static let side = 704
    private var stream: SCStream?
    private var ticking: Task<Void, Never>?
    private var resting: Task<Void, Never>?
    private var frames: [CVPixelBuffer] = []
    /// What the stream gave last. It gives nothing while the screen stands still.
    private let latest = Latest()

    private final class Latest: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?
        func set(_ b: CVPixelBuffer?) { lock.withLock { buffer = b } }
        func get() -> CVPixelBuffer? { lock.withLock { buffer } }
    }

    var running: Bool { stream != nil }

    func start(_ filter: SCContentFilter) async {
        resting?.cancel()
        resting = nil
        guard stream == nil else { return }
        let config = SCStreamConfiguration()
        (config.width, config.height) = (Self.side, Self.side)
        config.preservesAspectRatio = false  // square, as the pictures are
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        config.queueDepth = 8  // four of them are kept here
        config.showsCursor = false
        let made = SCStream(filter: filter, configuration: config, delegate: self)
        stream = made
        do {
            try made.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "film"))
            try await made.startCapture()
        } catch {
            stream = nil
            return
        }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1000 / Film.rate))
                self?.keep()
            }
        }
    }

    /// Goes on for a minute after a request, so that the next one has its last second at once;
    /// not past the game leaving the front.
    func rest() {
        guard stream != nil else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        resting?.cancel()
        resting = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != front { break }
            }
            self?.stop()
        }
    }

    func stop() {
        resting?.cancel()
        resting = nil
        ticking?.cancel()
        ticking = nil
        frames = []
        latest.set(nil)
        if let old = stream { Task { try? await old.stopCapture() } }
        stream = nil
    }

    private func keep() {
        guard let now = latest.get() else { return }
        frames.append(now)
        if frames.count > Self.rate - 1 { frames.removeFirst(frames.count - Self.rate + 1) }
    }

    /// The last second up to now, or nil while there is not a whole one.
    func clip() async -> Data? {
        guard let now = latest.get(), frames.count == Self.rate - 1 else { return nil }
        return await Self.encode(frames + [now])
    }

    private nonisolated static func encode(_ frames: [CVPixelBuffer]) async -> Data? {
        let file = FileManager.default.temporaryDirectory.appending(path: "solocoder-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let writer = try? AVAssetWriter(outputURL: file, fileType: .mp4) else { return nil }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000, AVVideoAllowFrameReorderingKey: false],
        ])
        let into = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        for (i, frame) in frames.enumerated() {
            for _ in 0..<100 {
                if input.isReadyForMoreMediaData { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            guard into.append(frame, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(rate))) else { return nil }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames.count), timescale: CMTimeScale(rate)))
        await writer.finishWriting()
        return writer.status == .completed ? try? Data(contentsOf: file) : nil
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        // An idle one has no picture.
        if type == .screen, let buffer = sample.imageBuffer { latest.set(buffer) }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in if self.stream === stream { self.stop() } }
    }
}
