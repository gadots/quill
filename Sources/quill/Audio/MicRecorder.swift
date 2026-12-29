import AVFoundation
import Foundation
import QuillCore

/// Records the default input device to a file via AVAudioEngine, encoding AAC
/// mono. Buffers stream straight to disk — nothing is held in memory, so
/// session length is unbounded.
///
/// With voice processing on (the default), Apple's echo canceller subtracts
/// speaker playback from the mic so the system track doesn't bleed into the
/// mic track. VoiceProcessingIO is a duplex unit, not an input effect: it
/// needs a rendered output path and one explicit mono client format on both
/// sides, or it silently delivers zeroed buffers (rca-001). A first-second
/// liveness check catches routes where even the correct graph stays silent
/// and restarts capture raw.
final class MicRecorder: @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case engineStartFailed(Error)
        case fileCreationFailed(Error)
        /// The offending format, already rendered. `Error` implies
        /// `Sendable` under Swift 6 and `AVAudioFormat` is a non-Sendable
        /// class, so the description is captured at the throw site rather
        /// than the format itself.
        case formatUnsupported(String)

        var description: String {
            switch self {
            case .engineStartFailed(let e): return "mic engine start failed: \(e)"
            case .fileCreationFailed(let e): return "mic file creation failed: \(e)"
            case .formatUnsupported(let f): return "can't downmix mic format \(f)"
            }
        }
    }

    private var engine = AVAudioEngine()
    private var file: AVAudioFile?

    /// Shown every buffer after it is written, for the live meter and the
    /// silent-track check (#6). Set before `start`.
    var levels: LevelMonitor?
    /// Self-test only: write silence in place of every captured buffer, the
    /// way a denied permission does, to prove the silence check catches it.
    var muted = false
    private var url: URL?
    private(set) var isRecording = false

    /// Capture-clock observations, used to align this track against the system
    /// track and to correct for the mic device's clock drifting from the tap's.
    /// Written from the tap callback, read on main at stop.
    private let clockLock = NSLock()
    private var clock = TrackClock()
    private(set) var nominalSampleRate: Double = 0

    /// Host time of the first captured buffer — this track's true start.
    var firstHostTime: UInt64? {
        clockLock.lock()
        defer { clockLock.unlock() }
        return clock.firstHostTime
    }

    /// Frames per second the device actually delivered, or nil if too little
    /// audio was captured to tell.
    var measuredSampleRate: Double? {
        clockLock.lock()
        defer { clockLock.unlock() }
        return clock.measuredRate
    }

    /// Silence inserted where the input skipped audio (#41), and how many holes.
    var dropouts: (frames: Int64, count: Int) {
        clockLock.lock()
        defer { clockLock.unlock() }
        return (clock.gapFrames, clock.gapCount)
    }

    /// Record the buffer on the clock and return the frames of silence that
    /// belong before it, if the input skipped audio.
    private func observe(_ time: AVAudioTime?, frames: AVAudioFrameCount, rate: Double) -> Int64 {
        let host = HostClock.hostTime(of: time)
        let sample = HostClock.sampleTime(of: time, rate: rate)
        clockLock.lock()
        defer { clockLock.unlock() }
        return clock.record(hostTime: host, sampleTime: sample, frames: Int64(frames))
    }

    /// Write the silence for a dropout ahead of the buffer that follows it, so
    /// the file stays on the device's timeline.
    private func fill(_ gap: Int64, format: AVAudioFormat, file: AVAudioFile) throws {
        guard gap > 0 else { return }
        try Silence.write(frames: gap, format: format, to: file)
        Silence.log(track: "mic", frames: gap, rate: format.sampleRate)
        levels?.feedSilence(.mic, frames: gap, format: format)
    }

    /// Write one captured buffer, then meter what went to disk.
    private func write(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) throws {
        if muted {
            try Silence.write(frames: Int64(buffer.frameLength), format: buffer.format, to: file)
            levels?.feedSilence(.mic, frames: Int64(buffer.frameLength), format: buffer.format)
        } else {
            try file.write(from: buffer)
            levels?.feed(.mic, buffer: buffer)
        }
    }

    // Liveness check state (voice-processing path only). Written from the tap
    // callback, read on main when deciding to fall back.
    private var livenessFrames = 0
    private var livenessPeak: Float = 0
    private var livenessSettled = false

    /// Start capturing the mic, encoding AAC into `url` (use a .caf extension
    /// — CAF needs no finalization pass, so a crash loses nothing written).
    func start(writingTo url: URL) throws {
        guard !isRecording else { return }
        self.url = url
        try attach(voiceProcessing: Config.micVoiceProcessing())
        isRecording = true
    }

    /// Stop capturing and finalize the file. Idempotent.
    func stop() {
        guard isRecording else { return }
        isRecording = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
    }

    // MARK: -

    /// Build the engine graph, create the AAC file, and start capture. Called
    /// once at start, and a second time (voiceProcessing: false) if the
    /// liveness check trips.
    private func attach(voiceProcessing: Bool) throws {
        engine = AVAudioEngine()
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

        nominalSampleRate = monoFormat.sampleRate
        clockLock.lock()
        clock = TrackClock(nominalRate: monoFormat.sampleRate, secondsPerHostTick: HostClock.secondsPerTick)
        clockLock.unlock()
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: monoFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        do {
            file = try AVAudioFile(
                forWriting: url!,
                settings: settings,
                commonFormat: monoFormat.commonFormat,
                interleaved: monoFormat.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }

        if voice {
            // Complete the duplex graph: VoiceProcessingIO must render to an
            // output device or the input side never produces audio. The mixer
            // has no sources — nothing is monitored or played — its connection
            // exists solely to give the unit a formatted output path.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: monoFormat)
            livenessFrames = 0
            livenessPeak = 0
            livenessSettled = false
            installVoiceTap(on: input, format: monoFormat)
        } else {
            try installRawTap(on: input, inputFormat: inputFormat, monoFormat: monoFormat)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            file = nil
            throw RecorderError.engineStartFailed(error)
        }

        let report = "mic: voiceProcessing=\(input.isVoiceProcessingEnabled) "
            + "input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat)\n"
        FileHandle.standardError.write(Data(report.utf8))
    }

    /// Voice-processing path: the unit converts to the mono client format
    /// itself, so tapped buffers write straight to the file. Tracks signal
    /// peak over the first second — an unsupported route (device pair, macOS
    /// AUVPAggregate defects) delivers callbacks full of digital zeros, and
    /// the only recovery is restarting raw.
    private func installVoiceTap(on input: AVAudioInputNode, format: AVAudioFormat) {
        let checkFrames = Int(format.sampleRate)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, when in
            guard let self, let file = self.file else { return }
            let gap = self.observe(when, frames: buffer.frameLength, rate: format.sampleRate)

            if !self.livenessSettled {
                let frames = Int(buffer.frameLength)
                if let data = buffer.floatChannelData?[0] {
                    for i in 0..<frames {
                        self.livenessPeak = max(self.livenessPeak, abs(data[i]))
                    }
                }
                self.livenessFrames += frames
                if self.livenessFrames >= checkFrames {
                    self.livenessSettled = true
                    if self.livenessPeak == 0 {
                        DispatchQueue.main.async { self.fallBackToRaw() }
                        return
                    }
                }
            }

            do {
                try self.fill(gap, format: format, file: file)
                try self.write(buffer, to: file)
            } catch {
                FileHandle.standardError.write(Data("mic track write failed: \(error)\n".utf8))
            }
        }
    }

    /// Raw path: tap at the device's native format and downmix to mono. Same
    /// sample rate on both sides, so the one-shot convert applies.
    private func installRawTap(
        on input: AVAudioInputNode,
        inputFormat: AVAudioFormat,
        monoFormat: AVAudioFormat
    ) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else {
            throw RecorderError.formatUnsupported("\(inputFormat)")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, when in
            guard let self, let file = self.file else { return }
            let gap = self.observe(when, frames: buffer.frameLength, rate: inputFormat.sampleRate)
            guard let mono = AVAudioPCMBuffer(
                pcmFormat: monoFormat,
                frameCapacity: buffer.frameCapacity
            ) else { return }
            do {
                try converter.convert(to: mono, from: buffer)
                try self.fill(gap, format: monoFormat, file: file)
                try self.write(mono, to: file)
            } catch {
                FileHandle.standardError.write(Data("mic track write failed: \(error)\n".utf8))
            }
        }
    }

    /// The voice-processing route delivered a full second of digital silence:
    /// tear the engine down and restart raw, discarding the silent prefix so
    /// the track's timestamps start at real audio.
    private func fallBackToRaw() {
        guard isRecording else { return }
        FileHandle.standardError.write(Data(
            "warning: voice processing delivered silence — restarting mic raw\n".utf8
        ))
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
        clockLock.lock()
        clock = TrackClock()
        clockLock.unlock()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
        do {
            try attach(voiceProcessing: false)
        } catch {
            FileHandle.standardError.write(Data(
                "mic raw fallback failed: \(error) — session continues without mic track\n".utf8
            ))
            file = nil
        }
    }
}
