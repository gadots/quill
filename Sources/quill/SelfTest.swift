import AVFoundation
import ArgumentParser
import Foundation
import QuillCore

/// Headless entry points into the capture and transcription paths, for the
/// macOS integration checks in `.github/workflows/ci.yml`. The
/// daemon only records from a menu-bar click, which a CI runner can't make;
/// these drive the same `RecordingSession` and `TranscriptionCoordinator` the
/// menu bar does, with nothing reimplemented, so what CI exercises is what a
/// user runs. Hidden from `--help`: not a user-facing feature.
struct SelfTest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "selftest",
        abstract: "Headless capture/transcription checks for CI.",
        shouldDisplay: false,
        subcommands: [SelfTestRecord.self, SelfTestTranscribe.self, SelfTestAnalyze.self, SelfTestPreprocess.self]
    )
}

struct SelfTestRecord: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record",
        abstract: "Record one session for a fixed time, then stop cleanly."
    )

    @Option(name: .long, help: "Recordings root.")
    var root: String

    @Option(name: .long, help: "How long to record, in seconds.")
    var seconds: Double = 10

    /// The daemon waits a minute; a CI step can't afford to.
    @Option(name: .long, help: "Seconds a track may stay silent before the silence alert fires.")
    var silenceAlertSeconds: Double = SilenceMonitor.defaultAlertSeconds

    /// Writes silence in place of that track's audio, the shape of a denied
    /// permission, so CI can prove the alert catches it (#6).
    @Option(name: .long, help: "Record silence on this track instead of its audio (mic or system).")
    var mute: String?

    /// Restarts a track partway through as a device change would (#8), for
    /// runners where nothing can be plugged in. Format: track@seconds,
    /// repeatable.
    @Option(name: .long, help: "Simulate a device change on a track at a time, e.g. mic@8 (repeatable).")
    var simulateChange: [String] = []

    func run() throws {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let seconds = self.seconds
        var changes: [(CaptureTrack, Double)] = []
        for spec in simulateChange {
            let parts = spec.split(separator: "@")
            guard parts.count == 2, let track = CaptureTrack(rawValue: String(parts[0])),
                  let at = Double(parts[1]), at >= 0
            else { throw ValidationError("--simulate-change takes track@seconds, like mic@8, not \(spec)") }
            changes.append((track, at))
        }
        let scheduled = changes
        let alertSeconds = silenceAlertSeconds
        var muted: CaptureTrack?
        if let mute {
            guard let track = CaptureTrack(rawValue: mute) else {
                throw ValidationError("--mute takes mic or system, not \(mute)")
            }
            muted = track
        }
        let muteTrack = muted
        try MainActor.assumeIsolated {
            let session = try RecordingSession(
                root: rootURL,
                silenceAlertSeconds: alertSeconds,
                mute: muteTrack
            )
            try session.start()
            for (track, at) in scheduled {
                let timer = Timer(timeInterval: at, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        FileHandle.standardError.write(Data("selftest: simulating a \(track.rawValue) device change\n".utf8))
                        session.simulateDeviceChange(track)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
            // stdout carries only the session path, so the workflow can
            // capture it while the recording is still running.
            print(session.dir.path)
            fflush(stdout)
            // Run the main loop rather than sleeping: the watchdog and the
            // recorders' events (#8) run on it, exactly as in the daemon.
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            session.stop()
            FileHandle.standardError.write(Data("selftest: stopped \(session.dir.lastPathComponent)\n".utf8))
        }
    }
}

struct SelfTestTranscribe: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcribe",
        abstract: "Transcribe every pending session under a root, as the daemon does at launch."
    )

    @Option(name: .long, help: "Recordings root.")
    var root: String

    @Option(name: .long, help: "Give up after this many seconds.")
    var timeout: Double = 1200

    func run() throws {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let fm = FileManager.default
        let pending = ((try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)) ?? [])
            .filter { !fm.fileExists(atPath: $0.appendingPathComponent("transcript.json").path) }
            .filter { url in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
        guard !pending.isEmpty else {
            FileHandle.standardError.write(Data("selftest: nothing pending under \(rootURL.path)\n".utf8))
            throw ExitCode(1)
        }

        // The coordinator publishes .idle or .failed once its queue drains;
        // that is the signal the whole batch is through.
        let done = Flag()
        let coordinator = TranscriptionCoordinator()
        Task {
            await coordinator.setStatusHandler { status in
                switch status {
                case .idle, .failed: done.set()
                case .transcribing: break
                }
            }
            await coordinator.resumePending(root: rootURL)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while !done.isSet, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        }
        guard done.isSet else {
            FileHandle.standardError.write(Data("selftest: timed out after \(Int(timeout)) s\n".utf8))
            throw ExitCode(1)
        }

        var missing = 0
        for dir in pending.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let transcript = dir.appendingPathComponent("transcript.json")
            if fm.fileExists(atPath: transcript.path) {
                print("✓ \(dir.lastPathComponent): transcript.json written")
            } else {
                print("✗ \(dir.lastPathComponent): no transcript")
                missing += 1
            }
        }
        if missing > 0 { throw ExitCode(1) }
    }
}

struct SelfTestAnalyze: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Check a session's tracks: signal present, and clicks aligned across tracks."
    )

    @Option(name: .long, help: "Session folder.")
    var session: String

    @Option(name: .long, help: "Largest acceptable median mic↔system skew, in ms.")
    var maxSkewMs: Double = 50

    /// The median alone hid #41: the skew grew through the session, and the
    /// clicks near the end were the ones past the limit. Every click must hold.
    @Option(name: .long, help: "Largest acceptable skew of any single click pair, in ms.")
    var maxAbsSkewMs: Double = 50

    @Option(name: .long, help: "Fewest clicks that must pair across the tracks.")
    var minPairs: Int = 5

    @Option(name: .long, help: "Write the JSON report here as well as to stdout.")
    var report: String?

    /// Clicks in the test signal are ≥1 s apart; anything closer is the same
    /// click's ringing, and anything further than the window is not its twin.
    static let minClickGap: TimeInterval = 0.4
    static let pairWindow: TimeInterval = 0.4

    func run() throws {
        let dir = URL(fileURLWithPath: session, isDirectory: true)
        let meta = try SessionMeta.read(from: dir)
        var failures: [String] = []
        if meta.status != .finished { failures.append("meta.json status is \(meta.status.rawValue), expected finished") }

        var result: [String: Any] = ["session": dir.lastPathComponent, "status": meta.status.rawValue]
        var onsetsBySpeaker: [String: [TimeInterval]] = [:]
        // The same onsets placed with the start offset alone, without the
        // measured-rate correction — so a report shows whether that
        // correction helped or hurt.
        var offsetOnlyBySpeaker: [String: [TimeInterval]] = [:]
        var tracks: [String: Any] = [:]
        var audible: Set<String> = []

        for track in meta.tracks {
            let url = dir.appendingPathComponent(track.file)
            let (samples, rate) = try Self.readMono(url)
            let levels = SignalAnalysis.levels(samples)
            let raw = SignalAnalysis.onsets(samples, sampleRate: rate, minGap: Self.minClickGap)
            let onsets = raw.map { track.alignment.sessionTime($0) }
            // A track restarted after a device change (#8) is several files;
            // each lands on its own offset, so their onsets simply add up.
            onsetsBySpeaker[track.speaker, default: []] += onsets
            offsetOnlyBySpeaker[track.speaker, default: []] += raw.map {
                TrackAlignment(offsetMs: track.offsetMs).sessionTime($0)
            }
            tracks[track.file] = [
                "seconds": Double(samples.count) / rate,
                "sample_rate": rate,
                "peak_dbfs": Self.dbfs(levels.peak),
                "rms_dbfs": Self.dbfs(levels.rms),
                "digitally_silent": levels.isDigitallySilent,
                "offset_ms": track.offsetMs,
                "rate_scale": track.rateScale,
                "onsets_s": onsets.map { ($0 * 1000).rounded() / 1000 },
            ]
            if !levels.isDigitallySilent { audible.insert(track.speaker) }
        }
        // Per speaker, not per file: a short segment cut by a device change
        // (#8) can hold nothing but the moment of switching.
        for speaker in Set(meta.tracks.map(\.speaker)).sorted() where !audible.contains(speaker) {
            let files = meta.tracks.filter { $0.speaker == speaker }.map(\.file).joined(separator: ", ")
            failures.append("\(files) digitally silent")
        }
        result["tracks"] = tracks
        // What the recorders filled with silence (#41), straight from meta.json.
        if let raw = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
           let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
            if let frames = json["dropout_frames"] { result["dropout_frames"] = frames }
            if let count = json["dropout_count"] { result["dropout_count"] = count }
        }

        if let mic = onsetsBySpeaker["me"], let system = onsetsBySpeaker["them"] {
            let deltas = SignalAnalysis.pairedDeltas(reference: system, other: mic, window: Self.pairWindow)
            let ms = deltas.map { $0 * 1000 }
            let median = SignalAnalysis.median(ms)
            result["paired_clicks"] = ms.count
            result["skew_ms"] = ms.map { $0.rounded() }
            result["median_skew_ms"] = median.map { $0.rounded() as Any } ?? NSNull()
            result["max_abs_skew_ms"] = ms.map(abs).max().map { $0.rounded() as Any } ?? NSNull()
            if let micRaw = offsetOnlyBySpeaker["me"], let systemRaw = offsetOnlyBySpeaker["them"] {
                let offsetOnly = SignalAnalysis.pairedDeltas(
                    reference: systemRaw, other: micRaw, window: Self.pairWindow
                ).map { $0 * 1000 }
                result["skew_ms_offset_only"] = offsetOnly.map { $0.rounded() }
                result["median_skew_ms_offset_only"] =
                    SignalAnalysis.median(offsetOnly).map { $0.rounded() as Any } ?? NSNull()
            }
            if ms.count < minPairs {
                failures.append("only \(ms.count) clicks paired across tracks (need \(minPairs))")
            }
            if let median, abs(median) > maxSkewMs {
                failures.append("median skew \(Int(median.rounded())) ms exceeds ±\(Int(maxSkewMs)) ms")
            }
            if let worst = ms.map(abs).max(), worst > maxAbsSkewMs {
                failures.append("a click pair is \(Int(worst.rounded())) ms apart, over ±\(Int(maxAbsSkewMs)) ms")
            }
        } else {
            failures.append("session lacks a mic or system track")
        }
        result["failures"] = failures
        result["ok"] = failures.isEmpty

        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        if let report { try data.write(to: URL(fileURLWithPath: report)) }
        FileHandle.standardOutput.write(data)
        print()
        if !failures.isEmpty { throw ExitCode(1) }
    }

    /// The whole file as mono Float32, channels averaged — the system track is
    /// stereo, and a click lands on both channels.
    static func readMono(_ url: URL) throws -> ([Float], Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        else { return ([], format.sampleRate) }
        try file.read(into: buffer)
        guard let channels = buffer.floatChannelData else { return ([], format.sampleRate) }

        let count = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: count)
        for c in 0..<channelCount {
            let data = channels[c]
            for i in 0..<count { mono[i] += data[i] / Float(channelCount) }
        }
        return (mono, format.sampleRate)
    }

    static func dbfs(_ value: Float) -> Double {
        value > 0 ? (20 * log10(Double(value)) * 10).rounded() / 10 : -200
    }
}

/// A one-way latch readable from the main loop and settable from any task.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
