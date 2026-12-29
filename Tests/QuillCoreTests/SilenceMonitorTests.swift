import Foundation
import Testing

@testable import QuillCore

@Suite("silence monitor")
struct SilenceMonitorTests {
    static let speech = WindowLevel(peak: 0.3, rms: 0.08)
    /// −60 dBFS: a quiet room on a real mic. Not silence, not signal.
    static let roomTone = WindowLevel(peak: 0.001, rms: 0.0004)
    static let dead = WindowLevel(peak: 0, rms: 0)

    /// What happened at which window index.
    struct Log {
        var events: [(window: Int, event: SilenceMonitor.Event)] = []
        var alerts: [(window: Int, event: SilenceMonitor.Event)] {
            events.filter { if case .silent = $0.event { return true } else { return false } }
        }
    }

    /// Feed both tracks one window at a time, mic first, for `windows` windows
    /// starting at `from`. A nil level skips that track's window entirely
    /// (it delivered nothing).
    @discardableResult
    static func run(
        _ monitor: inout SilenceMonitor,
        _ log: inout Log,
        from start: Int = 0,
        windows: Int,
        mic: (Int) -> WindowLevel?,
        system: (Int) -> WindowLevel?
    ) -> Int {
        for i in start..<(start + windows) {
            if let level = mic(i) {
                for e in monitor.ingest(level, track: .mic) { log.events.append((i, e)) }
            }
            if let level = system(i) {
                for e in monitor.ingest(level, track: .system) { log.events.append((i, e)) }
            }
        }
        return start + windows
    }

    @Test("a muted system track alerts after 60 s of the mic having sound, not before")
    func mutedSystemAlerts() {
        var monitor = SilenceMonitor()
        var log = Log()
        Self.run(&monitor, &log, windows: 599, mic: { _ in Self.speech }, system: { _ in Self.dead })
        #expect(log.events.isEmpty)

        Self.run(&monitor, &log, from: 599, windows: 1, mic: { _ in Self.speech }, system: { _ in Self.dead })
        #expect(log.events.count == 1)
        #expect(log.events.first?.event == SilenceMonitor.Event.silent(.system, sinceSeconds: 0))
        #expect(monitor.alerting == [.system])

        // It fires once per stretch, not every window after.
        Self.run(&monitor, &log, from: 600, windows: 100, mic: { _ in Self.speech }, system: { _ in Self.dead })
        #expect(log.events.count == 1)
    }

    @Test("the alert clears when the track has sound again, and the stretch is kept")
    func resumes() {
        var monitor = SilenceMonitor()
        var log = Log()
        let next = Self.run(&monitor, &log, windows: 700, mic: { _ in Self.speech }, system: { _ in Self.dead })
        Self.run(&monitor, &log, from: next, windows: 50, mic: { _ in Self.speech }, system: { _ in Self.speech })

        #expect(log.events.map(\.event) == [
            .silent(.system, sinceSeconds: 0),
            .resumed(.system, silentSeconds: 70),
        ])
        #expect(monitor.alerting.isEmpty)
        #expect(monitor.finish() == [
            SilenceMonitor.Stretch(track: .system, startSeconds: 0, endSeconds: 70, alerted: true),
        ])
    }

    @Test("a silent mic alerts while system audio has sound")
    func mutedMicAlerts() {
        var monitor = SilenceMonitor()
        var log = Log()
        Self.run(&monitor, &log, windows: 650, mic: { _ in Self.dead }, system: { _ in Self.speech })
        #expect(log.alerts.map(\.event) == [.silent(.mic, sinceSeconds: 0)])
    }

    @Test("both tracks quiet is a break, not a failure: no alert, but the stretch is recorded")
    func bothQuiet() {
        var monitor = SilenceMonitor()
        var log = Log()
        Self.run(&monitor, &log, windows: 1_200, mic: { _ in Self.dead }, system: { _ in Self.dead })
        #expect(log.events.isEmpty)
        #expect(monitor.finish() == [
            SilenceMonitor.Stretch(track: .mic, startSeconds: 0, endSeconds: 120, alerted: false),
            SilenceMonitor.Stretch(track: .system, startSeconds: 0, endSeconds: 120, alerted: false),
        ])
    }

    @Test("room tone on a real mic is never silence")
    func roomToneIsNotSilence() {
        var monitor = SilenceMonitor()
        var log = Log()
        Self.run(&monitor, &log, windows: 1_800, mic: { _ in Self.roomTone }, system: { _ in Self.speech })
        #expect(log.events.isEmpty)
        #expect(monitor.finish().isEmpty)
    }

    @Test("a cough on the other track isn't a conversation: 6 s of sound in the last minute is")
    func otherTrackNeedsRealSignal() {
        // 5.9 s of mic sound, then room tone: never enough.
        var quiet = SilenceMonitor()
        var log = Log()
        Self.run(&quiet, &log, windows: 1_200, mic: { $0 < 59 ? Self.speech : Self.roomTone }, system: { _ in Self.dead })
        #expect(log.events.isEmpty)

        // 6 s of mic sound in the minute: the alert fires at the minute.
        var enough = SilenceMonitor()
        log = Log()
        Self.run(&enough, &log, windows: 1_200, mic: { $0 < 60 ? Self.speech : Self.roomTone }, system: { _ in Self.dead })
        #expect(log.alerts.count == 1)
        #expect(log.alerts.first?.window == 599)
    }

    @Test("a track dead from the start alerts once the meeting gets going, dated from the start")
    func deadFromStartAlertsLater() {
        var monitor = SilenceMonitor()
        var log = Log()
        // Two silent minutes on both, then the mic talks. 6 s in, the system
        // track has been silent for over a minute while the mic had sound.
        Self.run(&monitor, &log, windows: 1_400, mic: { $0 < 1_200 ? Self.dead : Self.speech }, system: { _ in Self.dead })
        #expect(log.alerts.map(\.event) == [.silent(.system, sinceSeconds: 0)])
        #expect(log.alerts.first?.window == 1_259)
        // The mic's own two silent minutes were a shared pause: kept, not alerted.
        #expect(monitor.finish() == [
            SilenceMonitor.Stretch(track: .mic, startSeconds: 0, endSeconds: 120, alerted: false),
            SilenceMonitor.Stretch(track: .system, startSeconds: 0, endSeconds: 140, alerted: true),
        ])
    }

    @Test("a track that delivers no audio at all counts as silent")
    func stalledTrack() {
        var monitor = SilenceMonitor()
        var log = Log()
        Self.run(&monitor, &log, windows: 650, mic: { _ in Self.speech }, system: { _ in nil })
        #expect(log.alerts.map(\.event) == [.silent(.system, sinceSeconds: 0)])
        #expect(log.alerts.first?.window == 599)
        #expect(monitor.finish() == [
            SilenceMonitor.Stretch(track: .system, startSeconds: 0, endSeconds: 65, alerted: true),
        ])
    }

    @Test("a stalled track that comes back with its gap filled keeps the stretch from the stall")
    func stallThenFilledGap() {
        var monitor = SilenceMonitor()
        var log = Log()
        // 10 s of both, then the system track stops for 70 s.
        var next = Self.run(&monitor, &log, windows: 100, mic: { _ in Self.speech }, system: { _ in Self.speech })
        next = Self.run(&monitor, &log, from: next, windows: 700, mic: { _ in Self.speech }, system: { _ in nil })
        #expect(log.alerts.map(\.event) == [.silent(.system, sinceSeconds: 10)])
        // It catches up: the recorder fills the 70 s hole with silence, then
        // sound resumes.
        for _ in 0..<700 { _ = monitor.ingest(Self.dead, track: .system) }
        let back = monitor.ingest(Self.speech, track: .system)
        #expect(back == [SilenceMonitor.Event.resumed(.system, silentSeconds: 70)])
        #expect(monitor.finish() == [
            SilenceMonitor.Stretch(track: .system, startSeconds: 10, endSeconds: 80, alerted: true),
        ])
        _ = next
    }

    @Test("pauses shorter than the alert time are not recorded")
    func shortPausesDropped() {
        var monitor = SilenceMonitor()
        var log = Log()
        // System speaks, pauses 30 s, speaks again.
        Self.run(&monitor, &log, windows: 900, mic: { _ in Self.speech },
                 system: { (300..<600).contains($0) ? Self.dead : Self.speech })
        #expect(log.events.isEmpty)
        #expect(monitor.finish().isEmpty)
    }

    @Test("with one track watched there is nothing to compare against")
    func singleTrack() {
        var monitor = SilenceMonitor(tracks: [.mic])
        var log = Log()
        Self.run(&monitor, &log, windows: 1_200, mic: { _ in Self.dead }, system: { _ in Self.speech })
        #expect(log.events.isEmpty)

        var dropped = SilenceMonitor()
        dropped.stopWatching(.system)
        log = Log()
        Self.run(&dropped, &log, windows: 1_200, mic: { _ in Self.speech }, system: { _ in Self.dead })
        #expect(log.events.isEmpty)
    }

    @Test("the alert time is configurable, for the self-test")
    func customAlertTime() {
        var monitor = SilenceMonitor(alertSeconds: 5)
        var log = Log()
        Self.run(&monitor, &log, windows: 80, mic: { _ in Self.speech }, system: { _ in Self.dead })
        #expect(log.alerts.first?.window == 49)
        #expect(monitor.finish() == [
            SilenceMonitor.Stretch(track: .system, startSeconds: 0, endSeconds: 8, alerted: true),
        ])
    }

    @Test("meta.json gets both track keys, each a list of stretches")
    func metaValue() {
        let value = SilenceMonitor.metaValue([
            SilenceMonitor.Stretch(track: .system, startSeconds: 0.2, endSeconds: 16.3, alerted: true),
        ])
        #expect(value["mic"]?.isEmpty == true)
        #expect(value["system"]?.count == 1)
        let stretch = value["system"]?.first
        #expect(stretch?["start_ms"] as? Int == 200)
        #expect(stretch?["end_ms"] as? Int == 16_300)
        #expect(stretch?["alerted"] as? Bool == true)

        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        let text = data.flatMap { String(data: $0, encoding: .utf8) }
        #expect(text?.contains("\"end_ms\":16300") == true)
    }
}
