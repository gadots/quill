import Foundation

/// Folds a multi-channel track to mono by averaging its channels, so every
/// channel contributes.
///
/// The system track is stereo, and a call app can put a voice on one side
/// only. `AVAudioConverter` going from stereo to mono doesn't mix unless its
/// `downmix` flag is set; by default it follows a channel map and keeps the
/// first channel, which is what FluidAudio's file conversion does. Quill
/// mixes the channels itself before resampling, here, where the arithmetic
/// can be tested without AVFoundation (#7).
///
/// Averaging, not summing, so the result can't clip: a voice present on one
/// channel of two comes out 6 dB quieter, which speech recognition doesn't
/// mind, while a voice on both channels comes out at its own level.
public enum Downmix {
    /// Average `frameCount` frames of non-interleaved channels into `output`.
    /// One channel is copied as is.
    public static func average(
        channels: [UnsafePointer<Float>],
        frameCount: Int,
        into output: UnsafeMutablePointer<Float>
    ) {
        guard frameCount > 0 else { return }
        guard let first = channels.first else {
            output.initialize(repeating: 0, count: frameCount)
            return
        }
        guard channels.count > 1 else {
            output.update(from: first, count: frameCount)
            return
        }
        let scale = 1 / Float(channels.count)
        for i in 0..<frameCount {
            var sum: Float = 0
            for channel in channels { sum += channel[i] }
            output[i] = sum * scale
        }
    }

    /// Array form of `average(channels:frameCount:into:)`, for tests and for
    /// callers that already hold whole channels. Channels of unequal length
    /// are cut to the shortest.
    public static func average(_ channels: [[Float]]) -> [Float] {
        guard let shortest = channels.map(\.count).min(), shortest > 0 else { return [] }
        var output = [Float](repeating: 0, count: shortest)
        var pointers: [UnsafeMutableBufferPointer<Float>] = []
        defer { pointers.forEach { $0.deallocate() } }
        for channel in channels {
            let copy = UnsafeMutableBufferPointer<Float>.allocate(capacity: shortest)
            _ = copy.initialize(from: channel.prefix(shortest))
            pointers.append(copy)
        }
        output.withUnsafeMutableBufferPointer { out in
            average(
                channels: pointers.map { UnsafePointer($0.baseAddress!) },
                frameCount: shortest,
                into: out.baseAddress!
            )
        }
        return output
    }
}

/// The format quill hands to the speech model, and the arithmetic of getting
/// there. Pure numbers; the conversion itself is `AudioPreprocessor` in the
/// executable, which needs AVFoundation.
public enum PreprocessFormat {
    /// Parakeet's input rate. FluidAudio resamples anything else to this, so
    /// producing it up front makes its own conversion a pass-through.
    public static let sampleRate: Double = 16_000

    /// Source frames read per pass: ~0.34 s at 48 kHz, 128 KB of Float32 for
    /// a stereo chunk. The same input size FluidAudio feeds its own streaming
    /// converter, so `AVAudioConverter` is driven the way it already is in
    /// production; the point is only that memory doesn't grow with the meeting.
    public static let chunkFrames: Int = 16_384

    /// Frames a track of `sourceFrames` at `sourceRate` should have once
    /// resampled to `sampleRate`.
    public static func expectedFrames(sourceFrames: Int64, sourceRate: Double) -> Int64 {
        guard sourceRate > 0, sourceFrames > 0 else { return 0 }
        return Int64((Double(sourceFrames) * sampleRate / sourceRate).rounded())
    }

    /// Slack allowed between the resampled length and `expectedFrames`. A
    /// sample-rate converter can hold back or pad a filter's worth of frames
    /// at the ends; 20 ms at 16 kHz is far more than that and far less than
    /// anything a listener or the alignment would notice.
    public static let frameTolerance: Int64 = 320

    /// Whether a resampled length is the same recording as its source.
    public static func lengthMatches(outputFrames: Int64, sourceFrames: Int64, sourceRate: Double) -> Bool {
        abs(outputFrames - expectedFrames(sourceFrames: sourceFrames, sourceRate: sourceRate)) <= frameTolerance
    }
}
