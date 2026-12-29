import Foundation
import Testing

@testable import QuillCore

@Suite("signal analysis")
struct SignalAnalysisTests {
    /// `count` samples of silence with a short burst at each of `clicksAt`.
    private func track(
        seconds: Double,
        rate: Double,
        clicksAt: [Double],
        amplitude: Float = 0.8,
        noise: Float = 0
    ) -> [Float] {
        var samples = [Float](repeating: noise, count: Int(seconds * rate))
        for t in clicksAt {
            let start = Int(t * rate)
            for i in start..<min(start + Int(rate * 0.002), samples.count) {
                samples[i] = i.isMultiple(of: 2) ? amplitude : -amplitude
            }
        }
        return samples
    }

    @Test("levels report peak and RMS, and zeros are digitally silent")
    func levels() {
        #expect(SignalAnalysis.levels([]).isDigitallySilent)
        #expect(SignalAnalysis.levels([Float](repeating: 0, count: 100)).isDigitallySilent)

        let l = SignalAnalysis.levels([0.5, -0.5, 0.5, -0.5])
        #expect(l.peak == 0.5)
        #expect(abs(l.rms - 0.5) < 1e-6)
        #expect(!l.isDigitallySilent)
    }

    @Test("one onset per click, at the click's first sample")
    func onsetsOnePerClick() {
        let rate = 48_000.0
        let clicks = [0.5, 1.75, 3.0]
        let found = SignalAnalysis.onsets(
            track(seconds: 4, rate: rate, clicksAt: clicks), sampleRate: rate, minGap: 0.2
        )
        #expect(found.count == clicks.count)
        for (f, c) in zip(found, clicks) {
            #expect(abs(f - c) < 1 / rate * 2)
        }
    }

    @Test("a low noise floor doesn't produce onsets")
    func noiseFloorIgnored() {
        let rate = 16_000.0
        let found = SignalAnalysis.onsets(
            track(seconds: 2, rate: rate, clicksAt: [1.0], noise: 0.01),
            sampleRate: rate,
            minGap: 0.2
        )
        #expect(found.count == 1)
    }

    @Test("a silent track has no onsets")
    func silentHasNoOnsets() {
        #expect(SignalAnalysis.onsets([Float](repeating: 0, count: 48_000), sampleRate: 48_000, minGap: 0.2).isEmpty)
    }

    @Test("paired deltas are signed and drop onsets with no partner in the window")
    func pairing() {
        let deltas = SignalAnalysis.pairedDeltas(
            reference: [1.0, 2.0, 3.0, 9.0],
            other: [1.02, 1.99, 3.04],
            window: 0.3
        )
        #expect(deltas.count == 3)
        #expect(abs(deltas[0] - 0.02) < 1e-9)
        #expect(abs(deltas[1] + 0.01) < 1e-9)
        #expect(abs(deltas[2] - 0.04) < 1e-9)
    }

    @Test("median of odd, even and empty inputs")
    func median() {
        #expect(SignalAnalysis.median([]) == nil)
        #expect(SignalAnalysis.median([3, 1, 2]) == 2)
        #expect(SignalAnalysis.median([4, 1, 2, 3]) == 2.5)
    }
}
