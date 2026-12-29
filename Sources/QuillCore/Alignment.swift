import Foundation

/// Observations of a capture clock, accumulated as buffers arrive.
///
/// Tracks were aligned by `Date()` taken inside the capture callback, which is
/// not when the audio was captured: it trails by the buffer's own duration plus
/// whatever the scheduler added. Both callbacks already receive a host-time
/// stamp — the same clock for both tracks — so that is what gets recorded here.
///
/// Host ticks are stored raw; converting them to seconds needs the machine's
/// timebase, which is the caller's job. That keeps this type portable and
/// testable.
public struct TrackClock: Sendable, Equatable {
    /// A hole in the device's sample timeline shorter than this is rounding
    /// in the stamps, not lost audio.
    public static let minGapFrames: Int64 = 2
    /// A jump longer than this is a device restart or a sample clock reset,
    /// not a dropout. Filling it would pad the track with minutes of silence
    /// on the strength of one bad stamp.
    public static let maxGapSeconds: Double = 10
    /// A real dropout also shows up on the host clock. Accept a sample-time
    /// gap only when the host stamps account for at least this share of it, so
    /// a sample time counted in another rate domain never inserts silence.
    public static let minHostAgreement: Double = 0.5

    public let nominalRate: Double
    public let secondsPerHostTick: Double

    public private(set) var firstHostTime: UInt64?
    public private(set) var lastHostTime: UInt64 = 0
    /// Frames delivered strictly *before* `lastHostTime`. A buffer's stamp
    /// marks its first sample, so pairing it with the running total would
    /// count one buffer's worth of frames that hadn't elapsed yet.
    public private(set) var framesBeforeLastHostTime: Int64 = 0
    /// Frames on the track's timeline: audio delivered plus the silence
    /// inserted for dropouts.
    public private(set) var framesWritten: Int64 = 0
    /// Silence inserted where the device skipped audio, and how many holes.
    public private(set) var gapFrames: Int64 = 0
    public private(set) var gapCount: Int = 0

    /// Device sample time at which the next buffer should start, and the host
    /// stamp and length of the previous buffer, for the host cross-check.
    private var nextSampleTime: Double?
    private var previousHostTime: UInt64?
    private var previousFrames: Int64 = 0

    /// - Parameters:
    ///   - nominalRate: the rate the track's file is written at.
    ///   - secondsPerHostTick: the host clock's timebase (1 ns on Intel,
    ///     125/3 ns on Apple silicon). Only used to cross-check gaps.
    public init(nominalRate: Double = 48_000, secondsPerHostTick: Double = 1e-9) {
        self.nominalRate = nominalRate
        self.secondsPerHostTick = secondsPerHostTick
    }

    /// Record one buffer. Returns the frames of silence to write *before* it,
    /// so the file stays on the device's timeline when the device dropped
    /// audio.
    ///
    /// This is the bug #41 found: on GitHub's macOS VMs the tap's IO proc
    /// misses cycles, and each miss used to vanish from the file. The clicks
    /// after a hole landed 17-63 ms early, and since the rate below was
    /// frames ÷ elapsed, the missing frames read as a clock running 0.3-0.6%
    /// slow, a "drift" that the transcript merge then stretched across the
    /// whole track. A dropout is a step, not a slope; only filling it puts the
    /// later audio back where it happened.
    @discardableResult
    public mutating func record(hostTime: UInt64, sampleTime: Double? = nil, frames: Int64) -> Int64 {
        let gap = gapBefore(hostTime: hostTime, sampleTime: sampleTime)
        if gap > 0 {
            gapFrames += gap
            gapCount += 1
            framesWritten += gap
        }

        if firstHostTime == nil {
            firstHostTime = hostTime
        } else if hostTime > lastHostTime {
            lastHostTime = hostTime
            framesBeforeLastHostTime = framesWritten
        }
        framesWritten += frames

        if let sampleTime {
            nextSampleTime = sampleTime + Double(frames)
        } else if let expected = nextSampleTime {
            nextSampleTime = expected + Double(frames)
        }
        previousHostTime = hostTime
        previousFrames = frames
        return gap
    }

    private func gapBefore(hostTime: UInt64, sampleTime: Double?) -> Int64 {
        guard let sampleTime, sampleTime.isFinite,
              let expected = nextSampleTime,
              let previousHostTime, hostTime > previousHostTime,
              nominalRate > 0
        else { return 0 }

        let missing = (sampleTime - expected).rounded()
        guard missing >= Double(Self.minGapFrames),
              missing <= Self.maxGapSeconds * nominalRate
        else { return 0 }

        let hostElapsed = Double(hostTime - previousHostTime) * secondsPerHostTick
        let hostGap = hostElapsed - Double(previousFrames) / nominalRate
        guard hostGap >= Self.minHostAgreement * missing / nominalRate else { return 0 }
        return Int64(missing)
    }

    /// Host-tick span between the first and last observation, if there are two.
    public var span: (first: UInt64, last: UInt64)? {
        guard let firstHostTime, lastHostTime > firstHostTime else { return nil }
        return (firstHostTime, lastHostTime)
    }

    /// Frames per second this device actually delivered, given the wall-clock
    /// seconds the caller measured across `span`. Nil when too little has been
    /// observed to say anything. Dropouts count as elapsed frames: they were
    /// filled with silence, so what's left is the device clock's own rate.
    public func measuredRate(elapsed: TimeInterval) -> Double? {
        guard framesBeforeLastHostTime > 0, elapsed > 0 else { return nil }
        return Double(framesBeforeLastHostTime) / elapsed
    }

    /// `measuredRate` with the span converted by this clock's own timebase.
    public var measuredRate: Double? {
        guard let span else { return nil }
        return measuredRate(elapsed: Double(span.last - span.first) * secondsPerHostTick)
    }
}

/// Maps one track's own timeline onto the session's shared timeline.
///
/// Two corrections, and the second is the one that grows with meeting length:
/// the tracks don't start on the same buffer (`offsetMs`), and the mic engine
/// and the tap's aggregate run off different hardware clocks with nothing
/// reconciling them (`rateScale`). The sub-tap's drift compensation only
/// applies inside the aggregate. A 20 ppm difference is ~72 ms per hour, all of
/// it landing at the end of the meeting.
public struct TrackAlignment: Sendable, Equatable {
    public let offsetMs: Int
    /// nominal ÷ measured. 1.0 means no correction — either the clock was
    /// exact or there was no measurement to make.
    public let rateScale: Double

    public init(offsetMs: Int, rateScale: Double = 1) {
        self.offsetMs = offsetMs
        self.rateScale = TrackAlignment.isUsable(rateScale) ? rateScale : 1
    }

    /// Track-relative seconds → session-relative seconds.
    public func sessionTime(_ trackTime: TimeInterval) -> TimeInterval {
        TimeInterval(offsetMs) / 1000 + trackTime * rateScale
    }

    public func sessionMilliseconds(_ trackTime: TimeInterval) -> Int {
        Int((sessionTime(trackTime) * 1000).rounded())
    }

    /// A file's timestamps are laid out at the nominal rate, but the frames in
    /// it took `frames / measured` seconds to arrive. Scaling by nominal ÷
    /// measured puts them back on real time.
    public static func rateScale(nominal: Double, measured: Double?) -> Double {
        guard let measured, nominal > 0, measured > 0 else { return 1 }
        let scale = nominal / measured
        // A ratio further off than any real crystal means the measurement is
        // wrong: refuse to stretch the transcript on bad data.
        guard isUsable(scale), abs(scale - 1) <= maxPlausibleDrift else { return 1 }
        return scale
    }

    /// Audio crystals are specified within ~±50-100 ppm, so two devices
    /// disagree by a few hundred ppm at worst. 0.1% leaves headroom for that
    /// and still refuses what #41 saw: 0.3-0.6% read off a VM whose tap was
    /// dropping buffers, which would have added 13-22 s of skew per hour.
    public static let maxPlausibleDrift = 0.001

    private static func isUsable(_ scale: Double) -> Bool {
        scale.isFinite && scale > 0
    }
}
