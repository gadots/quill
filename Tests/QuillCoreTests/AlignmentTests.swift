import Foundation
import Testing

@testable import QuillCore

@Suite("track clock")
struct TrackClockTests {
    @Test("a clock with no observations has no span and no rate")
    func empty() {
        let c = TrackClock()
        #expect(c.firstHostTime == nil)
        #expect(c.span == nil)
        #expect(c.measuredRate(elapsed: 1) == nil)
    }

    @Test("one buffer fixes the start but can't measure a rate yet")
    func singleObservation() {
        var c = TrackClock()
        c.record(hostTime: 1_000, frames: 512)
        #expect(c.firstHostTime == 1_000)
        #expect(c.framesWritten == 512)
        #expect(c.span == nil)
        #expect(c.measuredRate(elapsed: 1) == nil)
    }

    @Test("the rate pairs a stamp with the frames that elapsed before it")
    func measuredRateExcludesTheUnelapsedBuffer() {
        // Three buffers of 480 frames. At the third stamp, 960 frames have
        // actually elapsed — not 1440; the third buffer's frames are only
        // starting at that instant.
        var c = TrackClock()
        c.record(hostTime: 0, frames: 480)
        c.record(hostTime: 10, frames: 480)
        c.record(hostTime: 20, frames: 480)

        #expect(c.framesWritten == 1_440)
        #expect(c.framesBeforeLastHostTime == 960)
        #expect(c.measuredRate(elapsed: 0.02) == 48_000)
    }

    @Test("an out-of-order stamp doesn't move the span backwards")
    func ignoresRegression() {
        var c = TrackClock()
        c.record(hostTime: 0, frames: 480)
        c.record(hostTime: 100, frames: 480)
        c.record(hostTime: 50, frames: 480)
        #expect(c.span?.last == 100)
    }
}

@Suite("track clock dropouts (#41)")
struct TrackClockDropoutTests {
    // 480-frame buffers at 48 kHz: 10 ms each, 10_000_000 host ticks at 1 ns.
    static let tick: UInt64 = 10_000_000

    @Test("a contiguous stream inserts no silence")
    func contiguous() {
        var c = TrackClock()
        for i in 0..<5 {
            let gap = c.record(hostTime: UInt64(i) * Self.tick, sampleTime: Double(i * 480), frames: 480)
            #expect(gap == 0)
        }
        #expect(c.gapFrames == 0)
        #expect(c.gapCount == 0)
        #expect(c.framesWritten == 2_400)
    }

    @Test("a skipped IO cycle comes back as exactly its frames of silence")
    func skippedCycle() {
        var c = TrackClock()
        c.record(hostTime: 0, sampleTime: 0, frames: 480)
        c.record(hostTime: Self.tick, sampleTime: 480, frames: 480)
        // Cycle 2 never reached the IO proc; the device kept counting.
        let gap = c.record(hostTime: 3 * Self.tick, sampleTime: 1_440, frames: 480)
        #expect(gap == 480)
        #expect(c.gapCount == 1)
        #expect(c.framesWritten == 1_920)
        // The silence elapsed before the third stamp, so it counts toward the
        // rate: the device ran at exactly 48 kHz, and that's what reads back.
        #expect(c.framesBeforeLastHostTime == 1_440)
        #expect(abs(c.measuredRate! - 48_000) < 0.001)
    }

    @Test("a sample-time jump the host clock doesn't confirm is not a dropout")
    func hostMustAgree() {
        // Sample time counted in another rate domain looks like a hole on
        // every buffer; the host stamps show no time went missing.
        var c = TrackClock()
        c.record(hostTime: 0, sampleTime: 0, frames: 480)
        let gap = c.record(hostTime: Self.tick, sampleTime: 1_440, frames: 480)
        #expect(gap == 0)
        #expect(c.gapFrames == 0)
    }

    @Test("a jump longer than any dropout is a reset, not ten seconds of silence")
    func resetIsNotFilled() {
        var c = TrackClock()
        c.record(hostTime: 0, sampleTime: 0, frames: 480)
        let gap = c.record(hostTime: 20_000_000_000, sampleTime: 960_480, frames: 480)
        #expect(gap == 0)
    }

    @Test("stamps without a sample time never insert silence")
    func noSampleTime() {
        var c = TrackClock()
        c.record(hostTime: 0, frames: 480)
        let gap = c.record(hostTime: 3 * Self.tick, frames: 480)
        #expect(gap == 0)
    }

    @Test("sub-frame rounding in the stamps is ignored")
    func rounding() {
        var c = TrackClock()
        c.record(hostTime: 0, sampleTime: 0.4, frames: 480)
        let gap = c.record(hostTime: Self.tick, sampleTime: 481.3, frames: 480)
        #expect(gap == 0)
    }
}

/// The #41 scenario end to end, with synthetic signal: two capture devices on
/// slightly different crystals, the system one starting first and dropping IO
/// cycles twice. Clicks at known instants go through each simulated device
/// into a "file", onsets are found with the same `SignalAnalysis` the CI check
/// uses, and the meta.json alignment is applied. Every click must come back
/// to its true session time.
@Suite("dropout-aware alignment, synthetic signal")
struct DropoutAlignmentTests {
    static let nominal = 48_000.0
    static let bufferFrames = 512
    static let clickFrames = 48
    /// Click instants, seconds after the mic starts.
    static let clicks = [1.0, 2.2, 3.7, 5.6, 6.9, 8.6, 10.0, 11.8, 13.05, 14.65]
    static let micStart = 10.0
    static let systemStart = 9.95   // the tap starts first, as in the CI runs
    static let micRate = nominal * 1.000_02
    static let systemRate = nominal * 0.999_97

    struct Capture {
        var samples: [Float] = []
        var clock = TrackClock()
    }

    /// One device: frames counted on its own crystal, host stamps on true
    /// time (1 ns ticks), and the IO cycles in `dropped` never delivered.
    static func capture(start: Double, rate: Double, dropped: Set<Int>, fillGaps: Bool) -> Capture {
        var out = Capture()
        out.clock = TrackClock(nominalRate: nominal, secondsPerHostTick: 1e-9)
        let clickStarts = clicks.map { Int(((micStart + $0 - start) * rate).rounded()) }
        let total = Int(16.0 * rate)
        var buffer = 0
        while buffer * bufferFrames < total {
            defer { buffer += 1 }
            guard !dropped.contains(buffer) else { continue }
            let first = buffer * bufferFrames
            let host = UInt64(((start + Double(first) / rate) * 1e9).rounded())
            let gap = fillGaps
                ? out.clock.record(hostTime: host, sampleTime: Double(first), frames: Int64(bufferFrames))
                : out.clock.record(hostTime: host, frames: Int64(bufferFrames))
            out.samples += [Float](repeating: 0, count: Int(gap))
            for i in first..<(first + bufferFrames) {
                out.samples.append(clickStarts.contains { i >= $0 && i < $0 + clickFrames } ? 0.8 : 0)
            }
        }
        return out
    }

    /// The buffers a dropout of `count` cycles starting near `at` seconds
    /// (mic-relative) would have carried on the system device.
    static func cycles(at: Double, count: Int) -> [Int] {
        let first = Int(((micStart + at - systemStart) * systemRate) / Double(bufferFrames))
        return Array(first..<(first + count))
    }

    /// Session-relative onset times for one track, aligned the way the
    /// transcript merge does it from meta.json's values.
    static func sessionOnsets(_ c: Capture, earliest: UInt64) -> [Double] {
        let offsetMs = Int((Double(c.clock.firstHostTime! - earliest) / 1e6).rounded())
        let alignment = TrackAlignment(
            offsetMs: offsetMs,
            rateScale: TrackAlignment.rateScale(nominal: nominal, measured: c.clock.measuredRate)
        )
        return SignalAnalysis.onsets(c.samples, sampleRate: nominal, minGap: 0.4)
            .map(alignment.sessionTime)
    }

    static let dropped = Set(cycles(at: 3.0, count: 3) + cycles(at: 9.3, count: 6))  // 32 ms + 64 ms

    @Test("every click lands within 2 ms of its true time, dropouts and drift included")
    func alignedWithinTolerance() throws {
        let mic = Self.capture(start: Self.micStart, rate: Self.micRate, dropped: [], fillGaps: true)
        let system = Self.capture(start: Self.systemStart, rate: Self.systemRate, dropped: Self.dropped, fillGaps: true)
        #expect(system.clock.gapCount == 2)
        #expect(system.clock.gapFrames == Int64(9 * Self.bufferFrames))

        let earliest = min(mic.clock.firstHostTime!, system.clock.firstHostTime!)
        let micOnsets = Self.sessionOnsets(mic, earliest: earliest)
        let systemOnsets = Self.sessionOnsets(system, earliest: earliest)
        try #require(micOnsets.count == Self.clicks.count)
        try #require(systemOnsets.count == Self.clicks.count)

        let truth = Self.clicks.map { Self.micStart + $0 - Self.systemStart }
        for i in truth.indices {
            #expect(abs(micOnsets[i] - truth[i]) < 0.002, "mic click \(i)")
            #expect(abs(systemOnsets[i] - truth[i]) < 0.002, "system click \(i)")
        }
        let skew = SignalAnalysis.pairedDeltas(reference: systemOnsets, other: micOnsets, window: 0.4)
        #expect(skew.count == Self.clicks.count)
        #expect(skew.map(abs).max()! < 0.002)
    }

    @Test("without the fill, the clicks after each dropout land early: the #41 symptom")
    func unfilledDropoutsMisalign() throws {
        let system = Self.capture(start: Self.systemStart, rate: Self.systemRate, dropped: Self.dropped, fillGaps: false)
        let earliest = system.clock.firstHostTime!
        let onsets = Self.sessionOnsets(system, earliest: earliest)
        try #require(onsets.count == Self.clicks.count)
        let truth = Self.clicks.map { Self.micStart + $0 - Self.systemStart }
        let errors = zip(onsets, truth).map { $0 - $1 }
        // Before the first hole: fine. After both: 96 ms early.
        #expect(abs(errors[0]) < 0.002)
        #expect(errors.last! < -0.090)
        // Counting delivered frames reads the dropouts as a 0.6% slow clock;
        // the plausibility guard refuses to stretch the track by it.
        let frameCountRate = system.clock.measuredRate!
        #expect(frameCountRate < Self.systemRate * 0.995)
        #expect(TrackAlignment.rateScale(nominal: Self.nominal, measured: frameCountRate) == 1)
    }
}

@Suite("track alignment")
struct TrackAlignmentTests {
    @Test("with no offset and no drift, track time is session time")
    func identity() {
        let a = TrackAlignment(offsetMs: 0)
        #expect(a.sessionTime(12.5) == 12.5)
        #expect(a.sessionMilliseconds(12.5) == 12_500)
    }

    @Test("a start offset shifts the whole track")
    func offsetShifts() {
        let a = TrackAlignment(offsetMs: 250)
        #expect(a.sessionMilliseconds(0) == 250)
        #expect(a.sessionMilliseconds(10) == 10_250)
    }

    @Test("a nominal rate with no measurement applies no correction")
    func noMeasurement() {
        #expect(TrackAlignment.rateScale(nominal: 48_000, measured: nil) == 1)
        #expect(TrackAlignment.rateScale(nominal: 0, measured: 48_000) == 1)
    }

    @Test("a drift beyond any real crystal is refused: what a dropping VM tap reads as")
    func rejectsVMDrift() {
        // #41: 47_712 Hz read off a hosted Mac whose tap was dropping cycles.
        #expect(TrackAlignment.rateScale(nominal: 48_000, measured: 47_712.35) == 1)
        // 200 ppm, a cheap USB interface against the built-in mic, still applies.
        #expect(TrackAlignment.rateScale(nominal: 48_000, measured: 48_000 * 1.000_2) != 1)
    }

    @Test("an implausible ratio is refused rather than stretching the transcript")
    func rejectsBadMeasurement() {
        // Half the expected rate is a broken measurement, not a crystal.
        #expect(TrackAlignment.rateScale(nominal: 48_000, measured: 24_000) == 1)
        #expect(TrackAlignment.rateScale(nominal: 48_000, measured: 0) == 1)
        #expect(TrackAlignment.rateScale(nominal: 48_000, measured: .nan) == 1)
    }

    @Test("a non-finite scale never reaches the timeline")
    func sanitisesScale() {
        #expect(TrackAlignment(offsetMs: 0, rateScale: .infinity).rateScale == 1)
        #expect(TrackAlignment(offsetMs: 0, rateScale: -1).rateScale == 1)
    }

    @Test("drift that would cost ~72 ms across an hour is corrected to under 10 ms")
    func hourLongDrift() {
        // 20 ppm fast: the device delivers 48_000.96 frames per real second,
        // so an hour of audio is timestamped ~72 ms long.
        let nominal = 48_000.0
        let measured = nominal * 1.000_02
        let scale = TrackAlignment.rateScale(nominal: nominal, measured: measured)

        let uncorrected = TrackAlignment(offsetMs: 0)
        let corrected = TrackAlignment(offsetMs: 0, rateScale: scale)

        let anHourOfFrames = 3_600.0
        let trueElapsed = anHourOfFrames * nominal / measured

        let errorBefore = abs(uncorrected.sessionTime(anHourOfFrames) - trueElapsed)
        let errorAfter = abs(corrected.sessionTime(anHourOfFrames) - trueElapsed)

        #expect(errorBefore > 0.070)
        #expect(errorAfter < 0.010)
    }

    @Test("two tracks drifting apart stay aligned at the end of a long session")
    func twoTrackDriftAtTheHour() {
        // The mic device runs 20 ppm fast, the tap's aggregate 15 ppm slow.
        let nominal = 48_000.0
        let mic = TrackAlignment(
            offsetMs: 0,
            rateScale: TrackAlignment.rateScale(nominal: nominal, measured: nominal * 1.000_02)
        )
        let system = TrackAlignment(
            offsetMs: 0,
            rateScale: TrackAlignment.rateScale(nominal: nominal, measured: nominal * 0.999_985)
        )

        // One real instant, an hour in, as each track timestamps it.
        let instant = 3_600.0
        let micTrackTime = instant * 1.000_02
        let systemTrackTime = instant * 0.999_985

        let gapBefore = abs(micTrackTime - systemTrackTime)
        let gapAfter = abs(mic.sessionTime(micTrackTime) - system.sessionTime(systemTrackTime))

        #expect(gapBefore > 0.100)
        #expect(gapAfter < 0.010)
    }
}
