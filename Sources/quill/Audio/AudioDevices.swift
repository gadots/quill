import CoreAudio
import Foundation

/// The system's default devices, and a listener for when one changes (#8).
/// Both recorders use it to tell a real device change from the noise of a
/// route notification that changed nothing.
enum AudioDevices {
    enum Direction {
        case input
        case output

        var selector: AudioObjectPropertySelector {
            self == .input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        }
    }

    /// The current default device, or nil if there is none (every input
    /// unplugged) or it can't be read.
    static func defaultDevice(_ direction: Direction) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: direction.selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    /// The device's name, for the log.
    static func name(of device: AudioObjectID?) -> String {
        guard let device else { return "none" }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name)
        guard status == noErr, let name else { return "device \(device)" }
        return name.takeRetainedValue() as String
    }

    /// A registered property listener; `remove()` unregisters it. Kept as an
    /// object so a recorder can't forget the queue and block it was
    /// registered with, which removal needs to match exactly.
    final class Listener {
        private let object: AudioObjectID
        private var address: AudioObjectPropertyAddress
        private let queue: DispatchQueue
        private let block: AudioObjectPropertyListenerBlock
        private var active = false

        /// Listen to `selector` on `object` (the system object by default),
        /// calling `handler` on `queue`. Nil if Core Audio refused, which is
        /// logged: the watchdog still catches a track that stops.
        init?(
            selector: AudioObjectPropertySelector,
            object: AudioObjectID = AudioObjectID(kAudioObjectSystemObject),
            queue: DispatchQueue,
            handler: @escaping @Sendable () -> Void
        ) {
            self.object = object
            self.address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            self.queue = queue
            self.block = { _, _ in handler() }
            let status = AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
            guard status == noErr else {
                FileHandle.standardError.write(Data(
                    "warning: audio property listener failed (OSStatus \(status)) — relying on the watchdog\n".utf8
                ))
                return nil
            }
            active = true
        }

        func remove() {
            guard active else { return }
            active = false
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }

        deinit { remove() }
    }
}
