@preconcurrency import AVFoundation

/// The microphone's buffers as the speech server takes them: 16 kHz mono 16-bit PCM.
/// Used on the audio thread only.
final class MicTap: @unchecked Sendable {
    private let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let wanted = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let send: @Sendable (Data) -> Void

    init?(from format: AVAudioFormat, to send: @escaping @Sendable (Data) -> Void) {
        guard let converter = AVAudioConverter(from: format, to: wanted) else { return nil }
        // With echo cancellation there can be several channels; the first is the clean one.
        if format.channelCount > 1 { converter.channelMap = [0] }
        (self.format, self.converter, self.send) = (format, converter, send)
    }

    func install(on input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in self.deliver(buffer) }
    }

    private func deliver(_ buffer: AVAudioPCMBuffer) {
        let room = AVAudioFrameCount(Double(buffer.frameLength) * wanted.sampleRate / format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: room) else { return }
        nonisolated(unsafe) var given = false
        var error: NSError?
        // `.noDataNow`, not the end: the resampler goes on into the next buffer without a click.
        converter.convert(to: out, error: &error) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        send(Data(bytes: samples, count: Int(out.frameLength) * 2))
    }
}

/// G.711 µ-law: a 16-bit sample in one byte, as on the telephone but at 16 kHz.
/// Half the Bluetooth between watch and iPhone, and no worse to recognise.
enum MuLaw {
    static func encode(_ pcm: Data) -> Data {
        var out = Data(capacity: pcm.count / 2)
        pcm.withUnsafeBytes { raw in
            for i in 0..<raw.count / 2 {
                let sample = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                let size = min(abs(sample), 32_635) + 132
                let exponent = Int.bitWidth - 1 - size.leadingZeroBitCount - 7
                out.append(~UInt8((sample < 0 ? 0x80 : 0) | exponent << 4 | (size >> (exponent + 3)) & 0x0F))
            }
        }
        return out
    }

    static func decode(_ data: Data) -> Data {
        var out = Data(capacity: data.count * 2)
        for byte in data {
            let bits = Int(~byte)
            let size = ((bits & 0x0F) << 3 + 132) << (bits >> 4 & 7) - 132
            withUnsafeBytes(of: Int16(bits & 0x80 != 0 ? -size : size).littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }
}
