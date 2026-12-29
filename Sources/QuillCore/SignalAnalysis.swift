import Foundation

/// Peak and RMS of one track, over the whole recording.
public struct TrackLevels: Sendable, Equatable {
    public let peak: Float
    public let rms: Float

    public init(peak: Float, rms: Float) {
        self.peak = peak
        self.rms = rms
    }

    /// Below this peak a track carries no signal at all — the shape of the
    /// TCC/cdhash failure, where capture "works" and every buffer is zeros.
    /// −80 dBFS: AAC round-trips of real silence sit well under it, and any
    /// audible signal sits well over it.
    public static let digitalSilencePeak: Float = 1e-4

    public var isDigitallySilent: Bool { peak < Self.digitalSilencePeak }
}

/// The signal checks the self-test runs on recorded tracks: is there any
/// signal, and where do impulsive events (clicks) land. Pure maths on sample
/// arrays, so it lives here and is unit-tested; reading the CAF files is the
/// caller's job.
public enum SignalAnalysis {
    public static func levels(_ samples: [Float]) -> TrackLevels {
        guard !samples.isEmpty else { return TrackLevels(peak: 0, rms: 0) }
        var peak: Float = 0
        var sumSquares: Double = 0
        for s in samples {
            peak = max(peak, abs(s))
            sumSquares += Double(s) * Double(s)
        }
        return TrackLevels(peak: peak, rms: Float((sumSquares / Double(samples.count)).squareRoot()))
    }

    /// Fraction of the track's peak a sample must reach to count as a click.
    /// Well above AAC pre-echo and the loopback noise floor, well below the
    /// click itself even after the encoder has softened it.
    public static let onsetThresholdFraction: Float = 0.3

    /// Times (track-relative seconds) at which the signal first crosses the
    /// threshold after at least `minGap` seconds below it. One onset per click,
    /// however many samples the click spans.
    public static func onsets(
        _ samples: [Float],
        sampleRate: Double,
        minGap: TimeInterval,
        thresholdFraction: Float = onsetThresholdFraction
    ) -> [TimeInterval] {
        let peak = levels(samples).peak
        guard peak >= TrackLevels.digitalSilencePeak, sampleRate > 0 else { return [] }
        let threshold = peak * thresholdFraction
        let gapFrames = Int((minGap * sampleRate).rounded())

        var result: [TimeInterval] = []
        var lastAbove: Int?
        for (i, s) in samples.enumerated() where abs(s) >= threshold {
            if let last = lastAbove, i - last < gapFrames {
                lastAbove = i
                continue
            }
            result.append(Double(i) / sampleRate)
            lastAbove = i
        }
        return result
    }

    /// For each onset in `reference`, the signed distance (other − reference)
    /// to the nearest onset in `other`, if one lies within `window`. Unpaired
    /// onsets are dropped rather than guessed at.
    public static func pairedDeltas(
        reference: [TimeInterval],
        other: [TimeInterval],
        window: TimeInterval
    ) -> [TimeInterval] {
        reference.compactMap { r in
            guard let nearest = other.min(by: { abs($0 - r) < abs($1 - r) }),
                  abs(nearest - r) <= window
            else { return nil }
            return nearest - r
        }
    }

    public static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
