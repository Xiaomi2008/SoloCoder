import Foundation

/// Takes what is being played out of what the mic hears, 256 samples at a time.
public protocol EchoRemover: AnyObject {
    /// Nil when it failed: the caller goes on without it.
    func clean(_ mic: [Float], played: [Float]) -> [Float]?
    func reset()
}

/// LocalVQE (github.com/localai-org/LocalVQE, Apache 2.0): a small neural model
/// for exactly that, about 2.5 ms of CPU for each 16 ms of sound.
///
/// In a real room (an iPhone's mic, a TV's speakers) it left the reply at -96 dB
/// and the person at full level, from the first second, with no delay to find
/// first, where the adaptive filter in `EchoCanceller` took off 8 to 16 dB.
///
/// `scripts/build_app.sh` puts the library and the model in the app. They are
/// loaded when voice mode needs them, so `swift run` works without.
public final class LocalVQE: EchoRemover {
    private typealias Process = @convention(c) (
        UInt, UnsafePointer<Float>, UnsafePointer<Float>, Int32, UnsafeMutablePointer<Float>) -> Int32
    private typealias Handle = @convention(c) (UInt) -> Void

    static let library = "liblocalvqe.dylib"
    static let model = "localvqe-v1.3-4.8M-f32.gguf"

    private let context: UInt
    private let process: Process
    private let resetContext: Handle
    private let free: Handle

    /// Nil when the library or the model is not there. `directory` holds both,
    /// for the checks; in the app they are in the bundle.
    public init?(directory: URL? = nil) {
        let bundle = Bundle.main
        guard let library = directory?.appendingPathComponent(Self.library)
                ?? bundle.privateFrameworksURL?.appendingPathComponent(Self.library),
              let model = directory?.appendingPathComponent(Self.model)
                ?? bundle.resourceURL?.appendingPathComponent(Self.model),
              FileManager.default.fileExists(atPath: model.path),
              let image = dlopen(library.path, RTLD_NOW | RTLD_LOCAL),
              let new = dlsym(image, "localvqe_new"), let process = dlsym(image, "localvqe_process_frame_f32"),
              let reset = dlsym(image, "localvqe_reset"), let free = dlsym(image, "localvqe_free")
        else { return nil }
        typealias New = @convention(c) (UnsafePointer<CChar>) -> UInt
        let context = unsafeBitCast(new, to: New.self)(model.path)
        guard context != 0 else { return nil }
        self.context = context
        self.process = unsafeBitCast(process, to: Process.self)
        resetContext = unsafeBitCast(reset, to: Handle.self)
        self.free = unsafeBitCast(free, to: Handle.self)
    }

    deinit { free(context) }

    public func clean(_ mic: [Float], played: [Float]) -> [Float]? {
        guard mic.count == played.count else { return nil }
        var out = [Float](repeating: 0, count: mic.count)
        return process(context, mic, played, Int32(mic.count), &out) == 0 ? out : nil
    }

    public func reset() { resetContext(context) }
}
