import CoreAudio
import Foundation

/// Keeps a Bluetooth headset's mic open for as long as voice mode is on.
///
/// AirPods change from music to calls when their mic opens, and back when it
/// closes. The change stops an audio engine; building the engine anew closes the
/// mic, so they change back, and opening it stops the engine again, for ever.
/// Held open here, apart from the engine, they change once, before it starts.
final class HeadsetHold {
    let device: AudioDeviceID
    private var proc: AudioDeviceIOProcID?

    /// Nil when the default mic is not a Bluetooth one: nothing else needs it.
    init?() {
        guard let device: AudioDeviceID = Self.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
              let transport: UInt32 = Self.read(device, kAudioDevicePropertyTransportType),
              transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        else { return nil }
        self.device = device
        // What it hears here is dropped: the engine is what listens.
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, { _, _, _, _, _ in }) == noErr, let proc else { return nil }
        guard AudioDeviceStart(device, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
            return nil
        }
    }

    deinit {
        guard let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
    }

    /// It is still the mic in use.
    var isCurrent: Bool {
        Self.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice) == device
    }

    /// The rates of the mic and the speaker: they move while a headset changes over.
    static func rates() -> [Double] {
        [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice].map { which in
            guard let device: AudioDeviceID = read(AudioObjectID(kAudioObjectSystemObject), which) else { return 0 }
            return read(device, kAudioDevicePropertyNominalSampleRate) ?? 0
        }
    }

    /// Until the rates have stood still for a while, or it has taken too long.
    static func settle(quiet: TimeInterval = 0.6, atMost: TimeInterval = 3) async {
        let began = Date()
        var last = rates(), since = Date()
        while Date().timeIntervalSince(since) < quiet, Date().timeIntervalSince(began) < atMost {
            try? await Task.sleep(for: .milliseconds(50))
            let now = rates()
            if now != last { (last, since) = (now, Date()) }
        }
    }

    private static func read<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { value in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, value.baseAddress!) == noErr ? value[0] : nil
        }
    }
}
