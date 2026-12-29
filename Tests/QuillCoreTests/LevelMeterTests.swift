import Foundation
import Testing

@testable import QuillCore

@Suite("level meter")
struct LevelMeterTests {
    @Test("100 ms windows at the device rate")
    func windowSize() {
        #expect(LevelMeter(sampleRate: 48_000).windowFrames == 4_800)
        #expect(LevelMeter(sampleRate: 44_100).windowFrames == 4_410)
        #expect(LevelMeter(sampleRate: 16_000).windowFrames == 1_600)
    }

    @Test("a window reports its peak and RMS once full, not before")
    func oneWindow() {
        var meter = LevelMeter(sampleRate: 1_000) // 100 frames a window
        #expect(meter.feed([Float](repeating: 0.5, count: 99)).isEmpty)
        let windows = meter.feed([-0.5])
        #expect(windows.count == 1)
        #expect(windows[0].peak == 0.5)
        #expect(abs(windows[0].rms - 0.5) < 1e-6)
    }

    @Test("windows split across buffers come out the same as one buffer")
    func splitBuffers() {
        let samples = (0..<1_000).map { Float(sin(Double($0) * 0.37)) * Float($0) / 1_000 }
        var whole = LevelMeter(sampleRate: 1_000)
        let expected = whole.feed(samples)

        var pieces = LevelMeter(sampleRate: 1_000)
        var got: [WindowLevel] = []
        var i = 0
        for size in [7, 130, 1, 333, 529] {
            got += pieces.feed(Array(samples[i..<(i + size)]))
            i += size
        }
        #expect(got.count == 10)
        #expect(got.count == expected.count)
        for (a, b) in zip(got, expected) {
            #expect(a.peak == b.peak)
            #expect(abs(a.rms - b.rms) < 1e-6)
        }
    }

    @Test("interleaved stereo reads both channels")
    func interleavedStereo() {
        // Left silent, right at 0.25: the window's peak is the right channel.
        var interleaved: [Float] = []
        for _ in 0..<100 { interleaved += [0, 0.25] }
        var meter = LevelMeter(sampleRate: 1_000, channels: 2)
        let windows = interleaved.withUnsafeBufferPointer { base in
            meter.feed(
                channelData: [
                    UnsafeBufferPointer(rebasing: base[0...]),
                    UnsafeBufferPointer(rebasing: base[1...]),
                ],
                frameCount: 100,
                stride: 2
            )
        }
        #expect(windows.count == 1)
        #expect(windows[0].peak == 0.25)
        // RMS over both channels' values: sqrt((0 + 0.0625) / 2).
        #expect(abs(windows[0].rms - Float((0.0625 / 2).squareRoot())) < 1e-6)
    }

    @Test("filled dropout silence counts as silent windows")
    func silenceFrames() {
        var meter = LevelMeter(sampleRate: 1_000)
        _ = meter.feed([Float](repeating: 0.9, count: 50))
        let windows = meter.feedSilence(frames: 270)
        // The first window holds the 0.9 samples; the next two are empty.
        #expect(windows.count == 3)
        #expect(windows[0].peak == 0.9)
        #expect(windows[1] == WindowLevel(peak: 0, rms: 0))
        #expect(windows[2] == WindowLevel(peak: 0, rms: 0))
        // 50 + 270 = 320 frames: 20 are left in the open window, so it
        // closes after 80 more, not before.
        #expect(meter.feed([Float](repeating: 0, count: 79)).isEmpty)
        #expect(meter.feed([0]).count == 1)
    }
}

@Suite("level display")
struct LevelDisplayTests {
    @Test("digital silence shows a dot, anything else a bar")
    func glyphs() {
        #expect(LevelDisplay.glyph(peak: 0) == LevelDisplay.silentGlyph)
        #expect(LevelDisplay.glyph(peak: 1e-5) == LevelDisplay.silentGlyph)
        // Below the floor but not dead: the lowest bar, so it's visibly alive.
        #expect(LevelDisplay.glyph(peak: 0.0005) == "▁")
        #expect(LevelDisplay.glyph(peak: 1) == "█")
        #expect(LevelDisplay.glyph(peak: 2) == "█")
    }

    @Test("bars grow with level and never overflow")
    func segments() {
        #expect(LevelDisplay.segments(peak: 0, count: 8) == 0)
        #expect(LevelDisplay.segments(peak: 0.0005, count: 8) == 0) // ≈ −66 dBFS
        #expect(LevelDisplay.segments(peak: 0.01, count: 8) == 3)   // −40 dBFS
        #expect(LevelDisplay.segments(peak: 0.1, count: 8) == 6)    // −20 dBFS
        #expect(LevelDisplay.segments(peak: 1, count: 8) == 8)
        #expect(LevelDisplay.segments(peak: 4, count: 8) == 8)

        var last = -1
        for db in stride(from: -60.0, through: 0, by: 3) {
            let n = LevelDisplay.segments(peak: Float(pow(10, db / 20)), count: 8)
            #expect(n >= last)
            last = n
        }
    }

    @Test("the menu meter is always the requested width")
    func bar() {
        #expect(LevelDisplay.bar(peak: 0) == "▯▯▯▯▯▯▯▯")
        #expect(LevelDisplay.bar(peak: 1) == "▮▮▮▮▮▮▮▮")
        #expect(LevelDisplay.bar(peak: 0.01).count == 8)
        #expect(LevelDisplay.bar(peak: 0.01, width: 4) == "▮▮▯▯")
    }
}
