import AVFoundation
import CoreAudio
import Foundation
import QuillCore

/// Records the default input device to a file via AVAudioEngine, as 16-bit
/// PCM mono in CAF (see `TrackFile` for why not AAC). Buffers stream straight
/// to disk — nothing is held in memory, so session length is unbounded.
///
/// With voice processing on, Apple's echo canceller subtracts speaker playback
/// from the mic so the system track doesn't bleed into the mic track.
/// VoiceProcessingIO is a duplex unit, not an input effect: it needs a
/// rendered output path and one explicit mono client format on both sides, or
/// it silently delivers zeroed buffers (rca-001). A first-second liveness
/// check catches routes where even the correct graph stays silent and
/// restarts capture raw.
///
/// One start/stop pair is one segment (#8). While a segment runs, the
/// recorder watches the engine's configuration and the default input device
/// and reports changes to the session, which decides when to restart onto the
/// next numbered file. Graph construction and teardown run on a private
/// control queue with a time limit, so a Core Audio call that hangs on a
/// vanishing Bluetooth device can't freeze the menu bar.
final class MicRecorder: TrackRecorder, @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case engineStartFailed(String)
        case fileCreationFailed(String)
        /// The offending format, already rendered. `Error` implies
        /// `Sendable` under Swift 6 and `AVAudioFormat` is a non-Sendable
        /// class, so the description is captured at the throw site rather
        /// than the format itself.
        case formatUnsupported(String)
        case noInputDevice

        var description: String {
            switch self {
            case .engineStartFailed(let e): return "mic engine start failed: \(e)"
            case .fileCreationFailed(let e): return "mic file creation failed: \(e)"
            case .formatUnsupported(let f): return "can't downmix mic format \(f)"
            case .noInputDevice: return "no input device"
            }
        }
    }

    let track = CaptureTrack.mic
    var levels: LevelMonitor?
    var muted = false
    var onEvent: (@Sendable (RecorderEvent) -> Void)?

    private let control = ControlQueue(label: "com.digimata.quill.mic-control")
    /// The running segment, readable without the control queue.
    private let active = Locked<SegmentWriter?>(nil)

    // Everything below is touched only on the control queue.
    private var engine: AVAudioEngine?
    private var url: URL?
    private var device: AudioObjectID?
    private var configObserver: NSObjectProtocol?
    private var deviceListener: AudioDevices.Listener?
    /// End of the last segment's audio, for the next segment's gap.
    private var lastEndHost: UInt64?
    /// Set once voice processing proved silent on this session's route;
    /// every later segment captures raw.
    private var preferRaw = false

    /// Start a segment writing to `url` (a .caf). PCM in CAF stays recoverable
    /// if quill dies before `stop`: `CAFRepair` fixes the one header field a
    /// crash leaves stale.
    func start(writingTo url: URL) throws {
        let voice = Config.micVoiceProcessing()
        try control.run { [self] in
            guard engine == nil else { return }
            self.url = url
            try attach(voiceProcessing: voice && !preferRaw, precedingEnd: lastEndHost)
        }
    }

    /// Stop the segment and close its file. Idempotent. If Core Audio doesn't
    /// let go within the time limit, closes the file without it: the file is
    /// complete up to the last write either way.
    func stop() -> CaptureSegment? {
        let writer = active.value
        do {
            return try control.run { [self] in teardown() }
        } catch {
            FileHandle.standardError.write(Data("mic: \(error) stopping the engine — segment closed without it\n".utf8))
            active.value = nil
            return writer?.finish()
        }
    }

    func current() -> SegmentWriter.Snapshot? {
        active.value?.snapshot()
    }

    // MARK: - control queue

    /// Build the engine graph, create the segment's file and start capture.
    private func attach(voiceProcessing: Bool, precedingEnd: UInt64?) throws {
        guard let url else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode

        var voice = voiceProcessing
        if voice {
            do {
                try input.setVoiceProcessingEnabled(true)
                // The live voice unit makes macOS treat the session like a
                // call and duck all other audio — meetings played through the
                // speakers would get quieter the moment recording starts.
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                FileHandle.standardError.write(Data(
                    "warning: mic voice processing unavailable (\(error)) — recording raw mic\n".utf8
                ))
                voice = false
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)
        // With no input device at all (the last one was unplugged) the node
        // reports a zero-rate format. Fail this attempt; the session retries.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw RecorderError.noInputDevice
        }

        // One explicit mono client format. With voice processing this is the
        // Voice I/O boundary format on both sides of the duplex unit — never
        // accept the inherited multichannel route format (a 9-channel device
        // yielded digital silence). Raw capture downmixes to the same shape;
        // speech models want one channel anyway.
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw RecorderError.formatUnsupported("\(inputFormat)")
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: TrackFile.recordingSettings(sampleRate: monoFormat.sampleRate, channels: 1),
                commonFormat: monoFormat.commonFormat,
                interleaved: monoFormat.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed("\(error)")
        }
        let writer = SegmentWriter(
            track: .mic,
            file: file,
            url: url,
            format: monoFormat,
            levels: levels,
            muted: muted,
            precedingEndHost: precedingEnd
        )

        if voice {
            // Complete the duplex graph: VoiceProcessingIO must render to an
            // output device or the input side never produces audio. The mixer
            // has no sources — nothing is monitored or played — its connection
            // exists solely to give the unit a formatted output path.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: monoFormat)
            installVoiceTap(on: input, format: monoFormat, writer: writer)
        } else {
            try installRawTap(on: input, inputFormat: inputFormat, monoFormat: monoFormat, writer: writer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            _ = writer.finish()
            throw RecorderError.engineStartFailed("\(error)")
        }

        self.engine = engine
        active.value = writer
        device = AudioDevices.defaultDevice(.input)
        observe(engine)

        let report = "mic: segment \(url.lastPathComponent) on \(AudioDevices.name(of: device)) "
            + "voiceProcessing=\(input.isVoiceProcessingEnabled) "
            + "input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat)\n"
        FileHandle.standardError.write(Data(report.utf8))
    }

    /// Watch the engine's graph and the default input device. Both report on
    /// the control queue, so they see the state `teardown` leaves.
    private func observe(_ engine: AVAudioEngine) {
        let queue = control.queue
        let engineID = ObjectIdentifier(engine)
        // AVAudioEngine posts this when its I/O unit's route or format
        // changed, and on macOS it has usually stopped itself by then.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            queue.async {
                guard let current = self.engine, ObjectIdentifier(current) == engineID else { return }
                if current.isRunning {
                    self.onEvent?(.route("engine_reconfigured"))
                } else {
                    FileHandle.standardError.write(Data("mic: engine stopped after a configuration change\n".utf8))
                    self.onEvent?(.deviceChanged("engine_stopped"))
                }
            }
        }
        // AirPods connecting move the default input. An engine still running
        // on the old device passes every callback check while recording the
        // wrong microphone, so a real move is a restart, not a suspicion.
        deviceListener = AudioDevices.Listener(
            selector: kAudioHardwarePropertyDefaultInputDevice,
            queue: queue
        ) { [weak self] in
            guard let self, self.engine != nil else { return }
            let now = AudioDevices.defaultDevice(.input)
            guard now != self.device else { return }
            FileHandle.standardError.write(Data(
                "mic: default input moved to \(AudioDevices.name(of: now))\n".utf8
            ))
            self.onEvent?(.deviceChanged("input_device_changed"))
        }
    }

    /// Ordered teardown: stop the engine, remove the tap, detach observers,
    /// close the file. Returns the segment that just ended.
    private func teardown() -> CaptureSegment? {
        guard let engine else { return nil }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        deviceListener?.remove()
        deviceListener = nil
        let segment = active.value?.finish()
        if let end = segment?.endHostTime { lastEndHost = end }
        active.value = nil
        self.engine = nil
        device = nil
        return segment
    }

    /// Voice-processing path: the unit converts to the mono client format
    /// itself, so tapped buffers write straight to the file. Tracks signal
    /// peak over the first second — an unsupported route (device pair, macOS
    /// AUVPAggregate defects) delivers callbacks full of digital zeros, and
    /// the only recovery is restarting raw.
    private func installVoiceTap(on input: AVAudioInputNode, format: AVAudioFormat, writer: SegmentWriter) {
        let checkFrames = Int(format.sampleRate)
        // Touched only from the serially invoked tap.
        final class Liveness: @unchecked Sendable {
            var frames = 0
            var peak: Float = 0
            var settled = false
        }
        let liveness = Liveness()
        let queue = control.queue
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, when in
            if !liveness.settled {
                let frames = Int(buffer.frameLength)
                if let data = buffer.floatChannelData?[0] {
                    for i in 0..<frames {
                        liveness.peak = max(liveness.peak, abs(data[i]))
                    }
                }
                liveness.frames += frames
                if liveness.frames >= checkFrames {
                    liveness.settled = true
                    if liveness.peak == 0 {
                        if let self { queue.async { self.fallBackToRaw(from: writer) } }
                        return
                    }
                }
            }
            let error = writer.write(
                buffer,
                hostTime: HostClock.hostTime(of: when),
                sampleTime: HostClock.sampleTime(of: when, rate: format.sampleRate)
            )
            if let error { self?.reportWriteFailure(error) }
        }
    }

    /// Raw path: tap at the device's native format and downmix to mono. Same
    /// sample rate on both sides, so the one-shot convert applies.
    private func installRawTap(
        on input: AVAudioInputNode,
        inputFormat: AVAudioFormat,
        monoFormat: AVAudioFormat,
        writer: SegmentWriter
    ) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else {
            throw RecorderError.formatUnsupported("\(inputFormat)")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, when in
            guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameCapacity) else {
                return
            }
            do {
                try converter.convert(to: mono, from: buffer)
            } catch {
                self?.reportWriteFailure("mic downmix failed: \(error)")
                return
            }
            let error = writer.write(
                mono,
                hostTime: HostClock.hostTime(of: when),
                sampleTime: HostClock.sampleTime(of: when, rate: inputFormat.sampleRate)
            )
            if let error { self?.reportWriteFailure(error) }
        }
    }

    private func reportWriteFailure(_ error: String) {
        FileHandle.standardError.write(Data("mic track write failed: \(error)\n".utf8))
        onEvent?(.writeFailed(error))
    }

    /// The voice-processing route delivered a full second of digital silence:
    /// tear the engine down and restart raw into the same file, discarding
    /// the silent prefix so the track's timestamps start at real audio. Not an
    /// interruption, since nothing was lost but zeros. Skipped if `writer` is
    /// no longer the current segment (the session restarted it meanwhile).
    private func fallBackToRaw(from writer: SegmentWriter) {
        guard active.value === writer, let url else { return }
        FileHandle.standardError.write(Data(
            "warning: voice processing delivered silence — restarting mic raw\n".utf8
        ))
        preferRaw = true
        let precedingEnd = lastEndHost
        _ = teardown()
        lastEndHost = precedingEnd
        try? FileManager.default.removeItem(at: url)
        do {
            try attach(voiceProcessing: false, precedingEnd: precedingEnd)
        } catch {
            FileHandle.standardError.write(Data(
                "mic raw fallback failed: \(error) — the watchdog will retry\n".utf8
            ))
        }
    }
}
