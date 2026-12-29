import AVFoundation
import Foundation

/// How track files are written while recording, and how they are shrunk once
/// the session is done.
///
/// While recording: 16-bit linear PCM in CAF. Every frame is the same size,
/// so whatever reached disk before a crash or `kill -9` is recoverable —
/// `CAFRepair` only has to set the data chunk's size. AAC, which quill used
/// before, can't survive that: its packets are variable-size and the packet
/// table that locates them is written only when the file is closed, so a
/// killed session's tracks read as empty (#39).
///
/// The price is size: ~5.8 MB per minute per channel at 48 kHz, so a
/// one-hour meeting is ~1 GB across both tracks. Once the session is
/// finished — transcribed, or handed to the on_stop hook — `compact` re-encodes
/// each track to AAC in CAF, which is what quill always stored at rest.
enum TrackFile {
    /// AVAudioFile settings for a track being recorded.
    static func recordingSettings(sampleRate: Double, channels: AVAudioChannelCount) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            // 16-bit is well past what speech recognition or playback of a
            // meeting needs, and half the size of the Float32 the taps deliver.
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    enum CompactResult {
        /// Re-encoded; sizes in bytes before and after.
        case compacted(before: Int64, after: Int64)
        /// Nothing to do: already compressed (older sessions), or no audio.
        case skipped
        /// Left as LPCM: the encode failed or didn't check out.
        case failed(String)
    }

    /// Frames of slack allowed between the PCM source and the AAC copy. The
    /// encoder works in 1024-frame packets and the packet table records the
    /// exact valid count, so the two should match; one packet either way is
    /// still the same recording.
    static let compactFrameTolerance: AVAudioFramePosition = 1024

    /// Frames read and encoded per pass.
    static let compactChunkFrames: AVAudioFrameCount = 65_536

    /// Re-encode a finished LPCM track to AAC in place. The AAC copy is
    /// written beside the original and swapped in only once it reads back
    /// with the same length, so a crash or a failure here leaves the PCM
    /// track — never a half-written one.
    static func compact(_ url: URL) -> CompactResult {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).compacting.caf")
        try? fm.removeItem(at: temp) // a leftover from an earlier crash
        // A track that never got a buffer; the transcript already said so.
        guard fileSize(url) > 0 else { return .skipped }

        do {
            let source = try AVAudioFile(forReading: url)
            let fileFormat = source.fileFormat
            guard fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else {
                return .skipped
            }
            guard source.length > 0 else { return .skipped }

            let processing = source.processingFormat
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: fileFormat.sampleRate,
                AVNumberOfChannelsKey: fileFormat.channelCount,
            ]
            do {
                let output = try AVAudioFile(
                    forWriting: temp,
                    settings: settings,
                    commonFormat: processing.commonFormat,
                    interleaved: processing.isInterleaved
                )
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: processing,
                    frameCapacity: compactChunkFrames
                ) else {
                    return .failed("couldn't allocate a buffer")
                }
                while source.framePosition < source.length {
                    try source.read(into: buffer, frameCount: compactChunkFrames)
                    if buffer.frameLength == 0 { break }
                    try output.write(from: buffer)
                }
                // `output` closes, writing the packet table, when it goes out
                // of scope at the end of this block.
            }

            let check = try AVAudioFile(forReading: temp)
            guard abs(check.length - source.length) <= compactFrameTolerance else {
                try? fm.removeItem(at: temp)
                return .failed("AAC copy has \(check.length) frames, source \(source.length)")
            }

            let before = fileSize(url)
            _ = try fm.replaceItemAt(url, withItemAt: temp)
            return .compacted(before: before, after: fileSize(url))
        } catch {
            try? fm.removeItem(at: temp)
            return .failed("\(error)")
        }
    }
}

private func fileSize(_ url: URL) -> Int64 {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
}

extension TrackFile.CompactResult {
    /// One line for transcribe.log, or nil when there is nothing to say.
    var logLine: String? {
        switch self {
        case let .compacted(before, after):
            let mb = { (b: Int64) in String(format: "%.1f MB", Double(b) / 1_000_000) }
            return "compacted to AAC: \(mb(before)) → \(mb(after))"
        case .skipped:
            return nil
        case .failed(let why):
            return "kept as PCM, compaction failed: \(why)"
        }
    }
}
