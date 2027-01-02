@preconcurrency import AVFoundation
import CoreImage
import SwiftUI
import UIKit

/// What the camera points at, for the live model: a small JPEG a second.
/// Nothing is stored.
final class LiveCamera: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "live-camera")
    private let output = AVCaptureVideoDataOutput()
    private let context = CIContext()
    private let onPicture: @Sendable (Data) -> Void
    // On `queue`.
    private var last = Date.distantPast
    private var running = false

    init(onPicture: @escaping @Sendable (Data) -> Void) { self.onPicture = onPicture }

    /// The width it was tried with; the model cuts the picture down itself.
    static let side = 896.0

    /// False when there is no such camera.
    func start(front: Bool) async -> Bool {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.begin(front: front)) }
        }
    }

    func stop() {
        queue.async {
            self.running = false
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func begin(front: Bool) -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        // The sound is voice mode's own; left on, this would take the microphone over.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.inputs.forEach(session.removeInput)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddInput(input) else { session.commitConfiguration(); return false }
        session.addInput(input)
        if session.outputs.isEmpty, session.canAddOutput(output) {
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            session.addOutput(output)
        }
        session.commitConfiguration()
        last = .distantPast
        running = true
        if !session.isRunning { session.startRunning() }
        return session.isRunning
    }

    var device: AVCaptureDevice? { (session.inputs.first as? AVCaptureDeviceInput)?.device }

    func turn(_ degrees: CGFloat) {
        queue.async {
            if let c = self.output.connection(with: .video), c.isVideoRotationAngleSupported(degrees) { c.videoRotationAngle = degrees }
        }
    }

    func captureOutput(_: AVCaptureOutput, didOutput sample: CMSampleBuffer, from _: AVCaptureConnection) {
        guard running, Date().timeIntervalSince(last) >= 1, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        last = Date()
        if let jpeg = Self.jpeg(CIImage(cvPixelBuffer: pixels), context) { onPicture(jpeg) }
    }

    static func jpeg(_ image: CIImage, _ context: CIContext) -> Data? {
        let scale = min(1, side / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: .init(scaleX: scale, y: scale))
        return context.jpegRepresentation(of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.6])
    }

    /// All black: the model has been told that this is a camera that is off.
    static let off: Data = {
        let context = CIContext()
        return jpeg(CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480)), context) ?? Data()
    }()
}

/// The camera's picture as it moves.
struct CameraPreview: UIViewRepresentable {
    let camera: LiveCamera
    /// Which one: a change is looked at anew.
    let front: Bool

    func makeUIView(context: Context) -> Screen {
        let view = Screen()
        view.video.session = camera.session
        view.video.videoGravity = .resizeAspectFill
        return view
    }
    func updateUIView(_ view: Screen, context: Context) { view.follow(camera) }

    final class Screen: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var video: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var level: AVCaptureDevice.RotationCoordinator?
        private var watching: NSKeyValueObservation?

        /// Upright on the screen and for the model, however the device is held: the
        /// front and back sensors, and an iPad's, are not mounted alike.
        func follow(_ camera: LiveCamera) {
            guard let device = camera.device, level?.device !== device else { return }
            let level = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: video)
            self.level = level
            watching = level.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] level, _ in
                let degrees = level.videoRotationAngleForHorizonLevelPreview
                camera.turn(degrees)
                Task { @MainActor in
                    if let c = self?.video.connection, c.isVideoRotationAngleSupported(degrees) { c.videoRotationAngle = degrees }
                }
            }
        }
    }
}
