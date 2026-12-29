import AVFoundation
import CoreAudio
import Foundation
import QuillCore

/// Records all system audio output to a file via a Core Audio process tap
/// (macOS 14.2+). No virtual device, no kernel extension — the tap mixes every
/// process's output to stereo and hands us buffers through a private aggregate
/// device. First use triggers the one-time "System Audio Recording" TCC prompt
/// and lights the purple recording indicator while active.
///
/// One start/stop pair is one segment (#8): each start builds a fresh tap and
/// aggregate, each stop destroys them. The tap's format is read once per
/// segment and the IO proc writes in it, so when a device change alters it
/// (AirPods switching to their call profile drop the rate) the segment is
/// wrong from that moment; a listener on the tap's format reports that, and
/// the session restarts into the next numbered file. Default-output changes
/// are reported too; they restart the track only if its callbacks stop.
final class SystemAudioRecorder: TrackRecorder, @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case tapCreationFailed(OSStatus)
        case tapFormatUnreadable(OSStatus)
        case aggregateCreationFailed(OSStatus)
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)
        case fileCreationFailed(String)

        var description: String {
            switch self {
            case .tapCreationFailed(let s):
                return "process tap creation failed (OSStatus \(s)) — check System Settings → Privacy & Security → Screen & System Audio Recording"
            case .tapFormatUnreadable(let s): return "couldn't read tap stream format (OSStatus \(s))"
            case .aggregateCreationFailed(let s): return "aggregate device creation failed (OSStatus \(s))"
            case .ioProcCreationFailed(let s): return "IO proc creation failed (OSStatus \(s))"
            case .deviceStartFailed(let s): return "device start failed (OSStatus \(s))"
            case .fileCreationFailed(let e): return "output file creation failed: \(e)"
            }
        }
    }

    let track = CaptureTrack.system
    var levels: LevelMonitor?
    var muted = false
    var onEvent: (@Sendable (RecorderEvent) -> Void)?

    private let control = ControlQueue(label: "com.digimata.quill.system-control")
    private let ioQueue = DispatchQueue(label: "com.digimata.quill.system-tap")
    /// The running segment, readable without the control queue.
    private let active = Locked<SegmentWriter?>(nil)

    // Everything below is touched only on the control queue.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var format: AVAudioFormat?
    private var outputDevice: AudioObjectID?
    private var listeners: [AudioDevices.Listener] = []
    /// End of the last segment's audio, for the next segment's gap.
    private var lastEndHost: UInt64?

    /// Start capturing system audio into `url` (a .caf) as 16-bit PCM. PCM in
    /// CAF stays recoverable if quill dies mid-meeting: `CAFRepair` fixes the
    /// one header field a crash leaves stale. See `TrackFile` for why not AAC.
    func start(writingTo url: URL) throws {
        try control.run { [self] in
            guard procID == nil else { return }
            do {
                try attach(url: url)
            } catch {
                cleanup()
                throw error
            }
        }
    }

    /// Stop capturing and close the file. Idempotent. If Core Audio doesn't
    /// let go within the time limit, closes the file without it.
    func stop() -> CaptureSegment? {
        let writer = active.value
        do {
            return try control.run { [self] in teardown() }
        } catch {
            FileHandle.standardError.write(Data("system: \(error) stopping the tap — segment closed without it\n".utf8))
            active.value = nil
            return writer?.finish()
        }
    }

    func current() -> SegmentWriter.Snapshot? {
        active.value?.snapshot()
    }

    // MARK: - control queue

    private func attach(url: URL) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "quill system tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr else { throw RecorderError.tapCreationFailed(status) }
        tapID = newTapID

        let format = try tapStreamFormat()
        self.format = format
        try createAggregateDevice(tapUUID: description.uuid)
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: TrackFile.recordingSettings(sampleRate: format.sampleRate, channels: format.channelCount),
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed("\(error)")
        }
        let writer = SegmentWriter(
            track: .system,
            file: file,
            url: url,
            format: format,
            levels: levels,
            muted: muted,
            precedingEndHost: lastEndHost
        )
        try installIOProc(format: format, writer: writer)
        active.value = writer
        outputDevice = AudioDevices.defaultDevice(.output)
        observe(format: format)

        FileHandle.standardError.write(Data(
            "system: segment \(url.lastPathComponent) output=\(AudioDevices.name(of: outputDevice)) tap=\(format)\n".utf8
        ))
    }

    /// Watch the tap's own format and the default output.
    private func observe(format: AVAudioFormat) {
        let queue = control.queue
        let rate = format.sampleRate
        let channels = format.channelCount
        if let listener = AudioDevices.Listener(
            selector: kAudioTapPropertyFormat,
            object: tapID,
            queue: queue,
            handler: { [weak self] in
                guard let self, self.procID != nil,
                      let now = try? self.tapStreamFormat(),
                      now.sampleRate != rate || now.channelCount != channels
                else { return }
                FileHandle.standardError.write(Data("system: tap format changed to \(now)\n".utf8))
                self.onEvent?(.deviceChanged("tap_format_changed"))
            }
        ) {
            listeners.append(listener)
        }
        if let listener = AudioDevices.Listener(
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            queue: queue,
            handler: { [weak self] in
                guard let self, self.procID != nil else { return }
                let now = AudioDevices.defaultDevice(.output)
                guard now != self.outputDevice else { return }
                self.outputDevice = now
                FileHandle.standardError.write(Data("system: default output moved to \(AudioDevices.name(of: now))\n".utf8))
                self.onEvent?(.route("output_device_changed"))
            }
        ) {
            listeners.append(listener)
        }
    }

    private func teardown() -> CaptureSegment? {
        guard procID != nil else { return nil }
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
        }
        cleanup()
        let segment = active.value?.finish()
        if let end = segment?.endHostTime { lastEndHost = end }
        active.value = nil
        return segment
    }

    private func tapStreamFormat() throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            throw RecorderError.tapFormatUnreadable(status)
        }
        return format
    }

    private func createAggregateDevice(tapUUID: UUID) throws {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "quill-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [[String: Any]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newAggregateID)
        guard status == noErr else { throw RecorderError.aggregateCreationFailed(status) }
        aggregateID = newAggregateID
    }

    private func installIOProc(format: AVAudioFormat, writer: SegmentWriter) throws {
        // A buffer list shaped for another format (the tap changed under a
        // running IO proc) must not be written as if it were this one.
        let expectedBuffers = format.isInterleaved ? 1 : Int(format.channelCount)
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) {
            [weak self] _, inInputData, inInputTime, _, _ in
            guard UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData)).count
                == expectedBuffers,
                let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inInputData, deallocator: nil)
            else { return }
            // The stamp the HAL already hands us, on the same clock the mic
            // tap is stamped from — far tighter than reading the wall clock
            // here, which trails by the buffer duration plus scheduling.
            let error = writer.write(
                buffer,
                hostTime: HostClock.hostTime(of: inInputTime),
                sampleTime: HostClock.sampleTime(of: inInputTime)
            )
            if let error, let self {
                FileHandle.standardError.write(Data("system track write failed: \(error)\n".utf8))
                self.onEvent?(.writeFailed(error))
            }
        }
        guard status == noErr, let procID else { throw RecorderError.ioProcCreationFailed(status) }

        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw RecorderError.deviceStartFailed(status) }
    }

    private func cleanup() {
        for listener in listeners { listener.remove() }
        listeners = []
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        format = nil
        outputDevice = nil
    }
}
