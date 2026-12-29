import Foundation

/// Peak and RMS of one short window of a track (#6). The live meter and the
/// silent-track check both run on these, never on raw samples.
public struct WindowLevel: Sendable, Equatable {
    public let peak: Float
    public let rms: Float

    public init(peak: Float, rms: Float) {
        self.peak = peak
        self.rms = rms
    }
}

/// Cuts a track's samples into fixed windows and reports each one's peak and
/// RMS as it completes. Fed from the capture callback, so it allocates nothing
/// per sample and keeps only the window in progress.
public struct LevelMeter: Sendable {
    /// Window length. 100 ms is short enough for a meter to look live and long
    /// enough that a 60 s silence check is 600 windows, not millions of samples.
    public static let windowSeconds: Double = 0.1

    public let sampleRate: Double
    public let channels: Int
    public let windowFrames: Int

    private var peak: Float = 0
    private var sumSquares: Double = 0
    private var frames = 0

    public init(sampleRate: Double, channels: Int = 1) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        windowFrames = max(1, Int((sampleRate * Self.windowSeconds).rounded()))
    }

    /// Feed `frameCount` frames. `channelData` holds one pointer per channel;
    /// `stride` is the distance between a channel's consecutive samples (1 for
    /// planar audio, the channel count for interleaved, where each pointer
    /// starts at its channel's first sample). Returns the windows this call
    /// completed, oldest first.
    public mutating func feed(
        channelData: [UnsafeBufferPointer<Float>],
        frameCount: Int,
        stride: Int = 1
    ) -> [WindowLevel] {
        var completed: [WindowLevel] = []
        var frame = 0
        while frame < frameCount {
            let n = min(windowFrames - frames, frameCount - frame)
            for channel in channelData {
                for k in frame..<(frame + n) {
                    let v = channel[k * stride]
                    peak = max(peak, abs(v))
                    sumSquares += Double(v) * Double(v)
                }
            }
            frames += n
            frame += n
            if frames == windowFrames { completed.append(closeWindow()) }
        }
        return completed
    }

    /// Mono convenience, for tests and for callers that already hold an array.
    public mutating func feed(_ mono: [Float]) -> [WindowLevel] {
        mono.withUnsafeBufferPointer { feed(channelData: [$0], frameCount: mono.count) }
    }

    /// Account for frames of digital silence without touching any memory: the
    /// silence a recorder writes into a dropout (#41) keeps the meter's
    /// timeline on the file's.
    public mutating func feedSilence(frames count: Int) -> [WindowLevel] {
        var completed: [WindowLevel] = []
        var remaining = count
        while remaining > 0 {
            let n = min(windowFrames - frames, remaining)
            frames += n
            remaining -= n
            if frames == windowFrames { completed.append(closeWindow()) }
        }
        return completed
    }

    private mutating func closeWindow() -> WindowLevel {
        let values = Double(frames * channels)
        let level = WindowLevel(peak: peak, rms: Float((sumSquares / values).squareRoot()))
        peak = 0
        sumSquares = 0
        frames = 0
        return level
    }
}

/// How a window's peak is drawn in the menu bar. Pure, so the mapping is
/// tested rather than eyeballed.
public enum LevelDisplay {
    /// The quietest level that still lights the meter. Room tone on a laptop
    /// mic sits around −60 to −50 dBFS, so anything quieter than this reads as
    /// "nothing to show" rather than as a sliver of signal.
    public static let floorDb: Double = -60

    /// Eight heights, lowest first, for the one-character menu-bar meter.
    public static let glyphs: [Character] = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]

    /// Shown instead of a bar when a track is digitally silent, so a dead
    /// track looks different from a quiet one at a glance.
    public static let silentGlyph: Character = "·"

    public static func dbfs(_ peak: Float) -> Double {
        peak > 0 ? 20 * log10(Double(peak)) : -.infinity
    }

    /// How many of `count` segments a peak lights: 0 for digital silence or
    /// anything at or under the floor, `count` at full scale.
    public static func segments(peak: Float, count: Int) -> Int {
        guard peak >= TrackLevels.digitalSilencePeak, count > 0 else { return 0 }
        let fraction = (dbfs(peak) - floorDb) / -floorDb
        guard fraction > 0 else { return 0 }
        return min(count, Int((fraction * Double(count)).rounded(.up)))
    }

    /// One character for the menu bar: the silent glyph for a dead track, the
    /// lowest bar for audio under the floor, taller bars as it gets louder.
    public static func glyph(peak: Float) -> Character {
        guard peak >= TrackLevels.digitalSilencePeak else { return silentGlyph }
        return glyphs[max(0, segments(peak: peak, count: glyphs.count) - 1)]
    }

    /// A wider meter for the menu itself, e.g. "▮▮▮▯▯▯▯▯".
    public static func bar(peak: Float, width: Int = 8) -> String {
        let lit = segments(peak: peak, count: width)
        return String(repeating: "▮", count: lit) + String(repeating: "▯", count: width - lit)
    }
}
