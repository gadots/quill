import AVFoundation
import ArgumentParser
import FluidAudio
import Foundation
import QuillCore

/// `quill selftest preprocess`: run one track through `AudioPreprocessor`
/// and report what reached the model's input (#7). With `--compare`, the
/// same track also goes through FluidAudio's own conversion — what quill
/// handed the model before — so one run shows whether a channel was being
/// lost. With `--transcribe`, both inputs are transcribed and the texts
/// compared. Peak memory is reported after each phase; it only ever rises,
/// so the preprocessor's own figure is the one taken before the others run.
struct SelfTestPreprocess: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "preprocess",
        abstract: "Convert one track to the model's input and report levels, length and peak memory."
    )

    @Option(name: .long, help: "Audio file (a track as recorded).")
    var input: String

    @Flag(name: .long, help: "Also convert with FluidAudio's own path and report its level.")
    var compare = false

    @Flag(name: .long, help: "Also transcribe the track as recorded and as preprocessed, and compare.")
    var transcribe = false

    @Flag(name: .long, help: "Fail unless the preprocessed audio carries the loudest channel's signal.")
    var expectSignal = false

    @Flag(name: .long, help: "Fail unless both transcripts are the same text (needs --transcribe).")
    var expectSameText = false

    @Option(name: .long, help: "Fail if peak memory after preprocessing exceeds this many MB.")
    var maxRssMb: Double?

    @Option(name: .long, help: "Write the JSON report here as well as to stdout.")
    var report: String?

    /// How far under the loudest channel the mono mix may sit and still count
    /// as carrying it: a voice on one of two channels averages to −6 dB, plus
    /// a dB for the resampler and rounding.
    static let signalToleranceDb: Double = 7

    func run() throws {
        let url = URL(fileURLWithPath: input)
        var result: [String: Any] = ["input": url.lastPathComponent]
        var failures: [String] = []

        let source = try Self.sourceLevels(url)
        result["source"] = [
            "frames": source.frames,
            "sample_rate": source.rate,
            "channels": source.channelRms.count,
            "seconds": Double(source.frames) / source.rate,
            "channel_rms_dbfs": source.channelRms.map(SelfTestAnalyze.dbfs),
        ]
        let loudest = source.channelRms.map(SelfTestAnalyze.dbfs).max() ?? -200

        let prepared = try AudioPreprocessor.prepare(url)
        defer { try? FileManager.default.removeItem(at: prepared.url) }
        let rssAfterPrepare = Self.peakRSSMegabytes()
        let output = try Self.levels(of: prepared.url)
        let expected = PreprocessFormat.expectedFrames(sourceFrames: source.frames, sourceRate: source.rate)
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: prepared.url.path)[.size] as? NSNumber)?
            .doubleValue ?? 0
        result["quill"] = [
            "frames": prepared.frames,
            "expected_frames": expected,
            "length_ok": PreprocessFormat.lengthMatches(
                outputFrames: prepared.frames, sourceFrames: source.frames, sourceRate: source.rate
            ),
            "rms_dbfs": SelfTestAnalyze.dbfs(output.rms),
            "peak_dbfs": SelfTestAnalyze.dbfs(output.peak),
            "seconds_to_prepare": (prepared.elapsed * 10).rounded() / 10,
            "file_mb": (fileBytes / 100_000).rounded() / 10,
            "peak_rss_mb": rssAfterPrepare,
            "log_line": prepared.logLine,
        ]

        if expectSignal, SelfTestAnalyze.dbfs(output.rms) < loudest - Self.signalToleranceDb {
            failures.append(
                "preprocessed audio is at \(SelfTestAnalyze.dbfs(output.rms)) dBFS RMS, "
                    + "the loudest source channel at \(loudest) dBFS"
            )
        }
        if let maxRssMb, rssAfterPrepare > maxRssMb {
            failures.append("peak memory after preprocessing \(rssAfterPrepare) MB exceeds \(maxRssMb) MB")
        }

        if compare {
            let before = Self.peakRSSMegabytes()
            let fluid = try Self.fluidAudioLevels(url)
            result["fluidaudio"] = [
                "path": fluid.path,
                "frames": fluid.frames,
                "rms_dbfs": SelfTestAnalyze.dbfs(fluid.levels.rms),
                "peak_dbfs": SelfTestAnalyze.dbfs(fluid.levels.peak),
                "peak_rss_mb_before": before,
                "peak_rss_mb_after": Self.peakRSSMegabytes(),
            ]
        }

        if transcribe {
            let texts = try Self.transcribeBoth(original: url, prepared: prepared.url)
            let same = Self.normalized(texts.asRecorded) == Self.normalized(texts.preprocessed)
            result["transcript"] = [
                "as_recorded": texts.asRecorded,
                "preprocessed": texts.preprocessed,
                "same_text": same,
            ]
            if expectSameText, !same {
                failures.append("the preprocessed transcript differs from the one of the track as recorded")
            }
        }

        result["failures"] = failures
        result["ok"] = failures.isEmpty
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        if let report { try data.write(to: URL(fileURLWithPath: report)) }
        FileHandle.standardOutput.write(data)
        print()
        if !failures.isEmpty { throw ExitCode(1) }
    }

    // MARK: - Measurements

    struct SourceLevels {
        let frames: Int64
        let rate: Double
        let channelRms: [Float]
    }

    /// Per-channel RMS of the track as recorded, read a chunk at a time.
    static func sourceLevels(_ url: URL) throws -> SourceLevels {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else {
            throw ValidationError("couldn't allocate a buffer")
        }
        var sums = [Double](repeating: 0, count: channels)
        var count = 0
        while file.framePosition < file.length {
            try file.read(into: buffer)
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { break }
            for c in 0..<channels {
                var sum: Double = 0
                for i in 0..<n { sum += Double(data[c][i]) * Double(data[c][i]) }
                sums[c] += sum
            }
            count += n
        }
        let rms = sums.map { count > 0 ? Float(($0 / Double(count)).squareRoot()) : 0 }
        return SourceLevels(frames: file.length, rate: format.sampleRate, channelRms: rms)
    }

    /// Peak and RMS of a mono file, read a chunk at a time.
    static func levels(of url: URL) throws -> TrackLevels {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else {
            throw ValidationError("couldn't allocate a buffer")
        }
        var accumulator = LevelAccumulator()
        while file.framePosition < file.length {
            try file.read(into: buffer)
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { break }
            accumulator.add(UnsafeBufferPointer(start: data[0], count: n))
        }
        return accumulator.levels
    }

    /// The conversion FluidAudio runs on a file URL, routed as its
    /// `AsrManager.transcribe(_ url:)` routes it: whole file in memory up to
    /// its streaming threshold, disk-backed above it.
    static func fluidAudioLevels(_ url: URL) throws -> (path: String, frames: Int, levels: TrackLevels) {
        let config = ASRConfig.default
        let file = try AVAudioFile(forReading: url)
        let estimated = Int(
            (Double(file.length) * Double(config.sampleRate) / file.processingFormat.sampleRate).rounded(.up)
        )
        if config.streamingEnabled, estimated > config.streamingThreshold {
            let (source, _) = try AudioSourceFactory().makeDiskBackedSource(
                from: url, targetSampleRate: config.sampleRate
            )
            defer { source.cleanup() }
            var accumulator = LevelAccumulator()
            let chunk = 65_536
            var scratch = [Float](repeating: 0, count: chunk)
            var offset = 0
            while offset < source.sampleCount {
                let n = min(chunk, source.sampleCount - offset)
                try scratch.withUnsafeMutableBufferPointer { buffer in
                    try source.copySamples(into: buffer.baseAddress!, offset: offset, count: n)
                }
                scratch.withUnsafeBufferPointer { accumulator.add(UnsafeBufferPointer(rebasing: $0[0..<n])) }
                offset += n
            }
            return ("disk-backed", source.sampleCount, accumulator.levels)
        }
        let samples = try AudioConverter().resampleAudioFile(url)
        return ("in-memory", samples.count, SignalAnalysis.levels(samples))
    }

    static func transcribeBoth(original: URL, prepared: URL) throws -> (asRecorded: String, preprocessed: String) {
        let model = try Config.transcriptionModel()
        let box = ResultBox()
        Task {
            do {
                let engine = ParakeetEngine(model: model)
                try await engine.prepare()
                let a = try await engine.transcribe(original)
                let b = try await engine.transcribe(prepared)
                await engine.release()
                box.set(.success((
                    a.map(\.text).joined(separator: " "),
                    b.map(\.text).joined(separator: " ")
                )))
            } catch {
                box.set(.failure(error))
            }
        }
        // Run the main loop while waiting, as `selftest transcribe` does,
        // rather than block it: model loading may need it.
        while !box.isSet {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        return try box.get()
    }

    /// Case and punctuation don't make two transcripts different.
    static func normalized(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Peak resident memory of this process so far, in MB. `ru_maxrss` is in
    /// bytes on macOS (kilobytes on Linux).
    static func peakRSSMegabytes() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return (Double(usage.ru_maxrss) / 100_000).rounded() / 10
    }
}

/// Peak and RMS over a stream of chunks.
private struct LevelAccumulator {
    private var peak: Float = 0
    private var sumSquares: Double = 0
    private var count = 0

    mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        for s in samples {
            peak = max(peak, abs(s))
            sumSquares += Double(s) * Double(s)
        }
        count += samples.count
    }

    var levels: TrackLevels {
        TrackLevels(peak: peak, rms: count > 0 ? Float((sumSquares / Double(count)).squareRoot()) : 0)
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<(String, String), Error>?

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    func set(_ value: Result<(String, String), Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> (asRecorded: String, preprocessed: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let result else { throw ValidationError("transcription never finished") }
        let (a, b) = try result.get()
        return (a, b)
    }
}
