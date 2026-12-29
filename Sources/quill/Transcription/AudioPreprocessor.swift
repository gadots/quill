import AVFoundation
import Foundation
import QuillCore

/// Turns a recorded track into what the speech model reads: 16 kHz mono
/// Float32, written to a temporary CAF, a chunk at a time (#7).
///
/// Two reasons this sits in front of the engine instead of handing it the
/// track as recorded:
///
/// - **Every channel counts.** The system track is stereo. FluidAudio's own
///   file conversion asks `AVAudioConverter` for mono without setting its
///   `downmix` flag, and without that flag the converter maps channels
///   instead of mixing them, keeping the left one. A voice the call app puts
///   on the right only would never reach the model. Here the channels are
///   averaged first (`Downmix`, in QuillCore and unit-tested) and the
///   converter only changes the sample rate.
/// - **Memory stays flat however long the meeting is.** The track is read
///   and converted `PreprocessFormat.chunkFrames` at a time; nothing grows
///   with its length but the output file on disk (~230 MB per hour). From
///   there FluidAudio's long-form path memory-maps it and transcribes it in
///   ~15 s windows with its own overlap and merging, which quill leaves alone.
///
/// The output goes to the system temporary folder, not the session folder:
/// recordings may live in a synced folder, and a crash must not leave half a
/// gigabyte there for the sync client to upload.
enum AudioPreprocessor {
    struct Prepared: Sendable {
        let url: URL
        let sourceFrames: Int64
        let sourceSampleRate: Double
        let sourceChannels: Int
        /// Frames in the 16 kHz output.
        let frames: Int64
        let elapsed: TimeInterval

        var seconds: Double { Double(frames) / PreprocessFormat.sampleRate }

        /// One line for transcribe.log.
        var logLine: String {
            let rate = sourceSampleRate.truncatingRemainder(dividingBy: 1000) == 0
                ? "\(Int(sourceSampleRate / 1000)) kHz"
                : String(format: "%.1f kHz", sourceSampleRate / 1000)
            let channels = sourceChannels == 1 ? "mono" : "\(sourceChannels) channels"
            return String(
                format: "prepared %@ %@ → 16 kHz mono, %.1f s, in %.1f s",
                rate, channels, seconds, elapsed
            )
        }
    }

    enum PreprocessError: Error, CustomStringConvertible {
        /// No frames to convert. Not a failure of the preprocessor: the
        /// engine reports an empty track in its own words.
        case empty
        case unsupported(String)
        case conversion(String)
        case lengthMismatch(output: Int64, expected: Int64)

        var description: String {
            switch self {
            case .empty: return "track has no audio"
            case .unsupported(let format): return "unsupported format \(format)"
            case .conversion(let why): return "conversion failed: \(why)"
            case let .lengthMismatch(output, expected):
                return "converted \(output) frames, expected \(expected)"
            }
        }
    }

    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-16k-\(UUID().uuidString).caf")
    }

    /// Convert `track` to 16 kHz mono at `output` (a new temporary file by
    /// default). The caller deletes the file when done with it. On any
    /// throw, nothing is left behind.
    static func prepare(_ track: URL, to output: URL = temporaryURL()) throws -> Prepared {
        let started = Date()
        // A recorder that died before its first buffer leaves a zero-byte
        // file, which AVAudioFile refuses with a generic error. Call it what
        // it is, so the caller can let the engine report it as usual.
        let attributes = try? FileManager.default.attributesOfItem(atPath: track.path)
        if (attributes?[.size] as? NSNumber)?.int64Value == 0 { throw PreprocessError.empty }
        let source = try AVAudioFile(forReading: track)
        guard source.length > 0 else { throw PreprocessError.empty }

        // `processingFormat` is deinterleaved Float32 whatever the file holds.
        let processing = source.processingFormat
        let channels = Int(processing.channelCount)
        let sourceRate = processing.sampleRate
        guard channels >= 1, sourceRate > 0,
              processing.commonFormat == .pcmFormatFloat32, !processing.isInterleaved,
              let monoAtSource = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false
              ),
              let target = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: PreprocessFormat.sampleRate,
                  channels: 1, interleaved: false
              )
        else { throw PreprocessError.unsupported("\(processing)") }

        let capacity = AVAudioFrameCount(PreprocessFormat.chunkFrames)
        guard let read = AVAudioPCMBuffer(pcmFormat: processing, frameCapacity: capacity),
              let mono = AVAudioPCMBuffer(pcmFormat: monoAtSource, frameCapacity: capacity)
        else { throw PreprocessError.conversion("couldn't allocate buffers") }

        let fm = FileManager.default
        try? fm.removeItem(at: output)
        var written: Int64 = 0
        do {
            // Scoped so the file is closed (and its header final) before the
            // length check reads it back.
            do {
                let file = try AVAudioFile(
                    forWriting: output,
                    settings: [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: PreprocessFormat.sampleRate,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ],
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                let feed = Feed(source: source, read: read, mono: mono)
                if sourceRate == PreprocessFormat.sampleRate {
                    // Already at the model's rate: the downmix is all there is.
                    while let buffer = try feed.next() {
                        try file.write(from: buffer)
                        written += Int64(buffer.frameLength)
                    }
                } else {
                    written = try resample(feed, from: monoAtSource, to: target, into: file)
                }
            }

            let check = try AVAudioFile(forReading: output)
            let expected = PreprocessFormat.expectedFrames(sourceFrames: source.length, sourceRate: sourceRate)
            guard PreprocessFormat.lengthMatches(
                outputFrames: check.length, sourceFrames: source.length, sourceRate: sourceRate
            ) else {
                throw PreprocessError.lengthMismatch(output: check.length, expected: expected)
            }
            written = check.length
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }

        return Prepared(
            url: output,
            sourceFrames: source.length,
            sourceSampleRate: sourceRate,
            sourceChannels: channels,
            frames: written,
            elapsed: Date().timeIntervalSince(started)
        )
    }

    /// Stream the mono feed through a rate-only converter into `file`.
    private static func resample(
        _ feed: Feed,
        from input: AVAudioFormat,
        to output: AVAudioFormat,
        into file: AVAudioFile
    ) throws -> Int64 {
        guard let converter = AVAudioConverter(from: input, to: output) else {
            throw PreprocessError.unsupported("no converter from \(input) to \(output)")
        }
        // The same settings FluidAudio uses for its own resampling, so a mono
        // track reaches the model as it did before this preprocessor existed.
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue

        let outCapacity = AVAudioFrameCount(
            (Double(PreprocessFormat.chunkFrames) * output.sampleRate / input.sampleRate).rounded(.up)
        ) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: outCapacity) else {
            throw PreprocessError.conversion("couldn't allocate the output buffer")
        }

        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if let buffer = feed.nextForConverter() {
                status.pointee = .haveData
                return buffer
            }
            status.pointee = .endOfStream
            return nil
        }

        var written: Int64 = 0
        while true {
            out.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: out, error: &error, withInputFrom: inputBlock)
            if let failure = feed.failure { throw failure }
            if status == .error {
                throw PreprocessError.conversion(error.map { "\($0)" } ?? "unknown converter error")
            }
            if out.frameLength > 0 {
                try file.write(from: out)
                written += Int64(out.frameLength)
            }
            if status == .endOfStream { break }
            // .inputRanDry can't happen: the feed never answers "no data
            // now", only data or end of stream. Guard against a converter
            // that says so anyway rather than spin.
            if status == .inputRanDry, feed.finished { break }
        }
        return written
    }

    /// Reads the source a chunk at a time and averages its channels into one.
    /// A class so the converter's input block, which Swift 6 requires to be
    /// `@Sendable`, can drive it; it is only ever touched from the thread
    /// running `prepare`, inside `convert`.
    private final class Feed: @unchecked Sendable {
        let source: AVAudioFile
        let read: AVAudioPCMBuffer
        let mono: AVAudioPCMBuffer
        private(set) var finished = false
        private(set) var failure: Error?

        init(source: AVAudioFile, read: AVAudioPCMBuffer, mono: AVAudioPCMBuffer) {
            self.source = source
            self.read = read
            self.mono = mono
        }

        /// The next chunk, downmixed, or nil at the end of the track.
        func next() throws -> AVAudioPCMBuffer? {
            guard !finished else { return nil }
            let remaining = source.length - source.framePosition
            guard remaining > 0 else {
                finished = true
                return nil
            }
            let frames = AVAudioFrameCount(min(Int64(read.frameCapacity), remaining))
            try source.read(into: read, frameCount: frames)
            let count = Int(read.frameLength)
            guard count > 0,
                  let inputs = read.floatChannelData,
                  let output = mono.floatChannelData
            else {
                finished = true
                return nil
            }
            let channelPointers = (0..<Int(read.format.channelCount)).map { UnsafePointer(inputs[$0]) }
            Downmix.average(channels: channelPointers, frameCount: count, into: output[0])
            mono.frameLength = read.frameLength
            return mono
        }

        /// `next()` for the converter's input block, which can't throw: a read
        /// error ends the stream and is kept for `resample` to rethrow.
        func nextForConverter() -> AVAudioPCMBuffer? {
            do {
                return try next()
            } catch {
                failure = error
                finished = true
                return nil
            }
        }
    }
}
