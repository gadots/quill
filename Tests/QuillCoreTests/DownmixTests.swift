import XCTest
@testable import QuillCore

final class DownmixTests: XCTestCase {
    /// A sine of `frequency` Hz, `seconds` long, at `rate`.
    private func tone(_ frequency: Float, seconds: Double = 0.5, rate: Double = 48_000, amplitude: Float = 0.5) -> [Float] {
        let count = Int(seconds * rate)
        return (0..<count).map { amplitude * sin(2 * .pi * frequency * Float($0) / Float(rate)) }
    }

    private func rms(_ samples: [Float]) -> Float { SignalAnalysis.levels(samples).rms }

    func testMonoPassesThroughUnchanged() {
        let mono = tone(440)
        XCTAssertEqual(Downmix.average([mono]), mono)
    }

    /// The case #7 exists for: a voice on one side of the system track must
    /// survive, whichever side it is on.
    func testSignalOnOneChannelSurvivesOnEitherSide() {
        let voice = tone(300)
        let silence = [Float](repeating: 0, count: voice.count)

        let leftOnly = Downmix.average([voice, silence])
        let rightOnly = Downmix.average([silence, voice])

        // Half the amplitude: −6 dB, nowhere near silence.
        XCTAssertEqual(rms(leftOnly), rms(voice) / 2, accuracy: 1e-4)
        XCTAssertEqual(rms(rightOnly), rms(voice) / 2, accuracy: 1e-4)
        XCTAssertFalse(SignalAnalysis.levels(rightOnly).isDigitallySilent)
    }

    func testBothChannelsContribute() {
        let left = tone(300)
        let right = tone(700)
        let mixed = Downmix.average([left, right])
        for i in stride(from: 0, to: mixed.count, by: 97) {
            XCTAssertEqual(mixed[i], (left[i] + right[i]) / 2, accuracy: 1e-6)
        }
    }

    func testIdenticalChannelsKeepTheirLevel() {
        let voice = tone(440)
        XCTAssertEqual(rms(Downmix.average([voice, voice])), rms(voice), accuracy: 1e-5)
    }

    func testFullScaleOnBothChannelsDoesNotClip() {
        let loud = [Float](repeating: 1, count: 1000)
        XCTAssertEqual(SignalAnalysis.levels(Downmix.average([loud, loud])).peak, 1, accuracy: 1e-6)
    }

    func testMoreThanTwoChannelsAverageAll() {
        let a = [Float](repeating: 0.3, count: 10)
        let b = [Float](repeating: 0.6, count: 10)
        let c = [Float](repeating: 0.0, count: 10)
        for value in Downmix.average([a, b, c]) { XCTAssertEqual(value, 0.3, accuracy: 1e-6) }
    }

    func testUnequalChannelsAreCutToTheShortest() {
        XCTAssertEqual(Downmix.average([[1, 1, 1], [1]]).count, 1)
        XCTAssertEqual(Downmix.average([]), [])
        XCTAssertEqual(Downmix.average([[], [1]]), [])
    }

    /// The pointer form is what the preprocessor runs per chunk; it must
    /// agree with the array form chunk by chunk, so chunking can't change
    /// the result.
    func testChunkedPointerFormMatchesWholeArray() {
        let left = tone(300, seconds: 1)
        let right = tone(500, seconds: 1)
        let whole = Downmix.average([left, right])

        var chunked: [Float] = []
        let chunk = 4096
        var start = 0
        while start < left.count {
            let n = min(chunk, left.count - start)
            var out = [Float](repeating: 0, count: n)
            left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    out.withUnsafeMutableBufferPointer { o in
                        Downmix.average(
                            channels: [l.baseAddress! + start, r.baseAddress! + start],
                            frameCount: n,
                            into: o.baseAddress!
                        )
                    }
                }
            }
            chunked += out
            start += n
        }
        XCTAssertEqual(chunked, whole)
    }

    func testExpectedFramesAtCommonRates() {
        // Two hours at 48 kHz → two hours at 16 kHz.
        let twoHours: Int64 = 2 * 3600 * 48_000
        XCTAssertEqual(PreprocessFormat.expectedFrames(sourceFrames: twoHours, sourceRate: 48_000), 2 * 3600 * 16_000)
        XCTAssertEqual(PreprocessFormat.expectedFrames(sourceFrames: 44_100, sourceRate: 44_100), 16_000)
        XCTAssertEqual(PreprocessFormat.expectedFrames(sourceFrames: 16_000, sourceRate: 16_000), 16_000)
        XCTAssertEqual(PreprocessFormat.expectedFrames(sourceFrames: 0, sourceRate: 48_000), 0)
        XCTAssertEqual(PreprocessFormat.expectedFrames(sourceFrames: 100, sourceRate: 0), 0)
    }

    func testLengthCheckAllowsConverterSlackOnly() {
        let source: Int64 = 48_000 * 60
        XCTAssertTrue(PreprocessFormat.lengthMatches(outputFrames: 16_000 * 60, sourceFrames: source, sourceRate: 48_000))
        XCTAssertTrue(PreprocessFormat.lengthMatches(outputFrames: 16_000 * 60 - 200, sourceFrames: source, sourceRate: 48_000))
        // A second missing is a lost chunk, not converter slack.
        XCTAssertFalse(PreprocessFormat.lengthMatches(outputFrames: 16_000 * 59, sourceFrames: source, sourceRate: 48_000))
    }
}
