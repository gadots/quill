import Foundation
import Testing

@testable import QuillCore

/// The per-track health reducer (#8), on plain integers: no audio devices,
/// no TCC, no real-time sleeps. Scenarios follow upstream 8c46659's tests,
/// plus the forced restart on a device change and the slow retries of a
/// degraded track that this port adds.
@Suite("capture health")
struct CaptureHealthTests {
    private let policy: CapturePolicy = {
        var p = CapturePolicy()
        p.startupGraceMs = 5000
        p.staleThresholdMs = 3000
        p.routeDebounceMs = 750
        p.retryDelaysMs = [0, 500, 2000]
        p.stabilityWindowMs = 5000
        p.finalTailToleranceMs = 3000
        p.degradedRetryMs = 30_000
        return p
    }()

    private func machine(startMs: Int = 0) -> TrackHealthMachine {
        TrackHealthMachine(track: .mic, policy: policy, startMs: startMs)
    }

    private func writing(first: Int, last: Int) -> TrackTelemetry {
        TrackTelemetry(firstWriteMs: first, lastWriteMs: last, lastBufferEndMs: last)
    }

    /// A machine that started, wrote, stalled and got its first restart.
    private func stalledOnce() -> TrackHealthMachine {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        _ = m.tick(nowMs: 5000, telemetry: writing(first: 500, last: 1000))
        return m
    }

    // MARK: startup

    @Test("no buffers within the startup grace keeps the track starting")
    func startupGrace() {
        var m = machine()
        #expect(m.tick(nowMs: 4000, telemetry: TrackTelemetry()) == nil)
        #expect(m.state == .starting)
    }

    @Test("the first buffer makes a starting track healthy")
    func firstBuffer() {
        var m = machine()
        #expect(m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900)) == nil)
        #expect(m.state == .healthy)
    }

    @Test("no buffer by the end of the grace restarts the track")
    func startupExpiry() {
        var m = machine()
        #expect(m.tick(nowMs: 6000, telemetry: TrackTelemetry()) == .restart(attempt: 1, delayMs: 0))
        #expect(m.state == .recovering)
        #expect(m.interruptions.first?.reason == "no_audio")
    }

    // MARK: stalls

    @Test("recent buffers keep a track healthy")
    func recentBuffers() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        #expect(m.tick(nowMs: 3000, telemetry: writing(first: 500, last: 2900)) == nil)
        #expect(m.state == .healthy)
    }

    @Test("a stalled callback opens one episode, not one per tick")
    func stallOnce() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        let stalled = writing(first: 500, last: 1000)
        #expect(m.tick(nowMs: 5000, telemetry: stalled) == .restart(attempt: 1, delayMs: 0))
        #expect(m.interruptions.count == 1)
        #expect(m.interruptions[0].reason == "callback_stalled")
        #expect(m.interruptions[0].detectedMs == 5000)
        #expect(m.tick(nowMs: 6000, telemetry: stalled) == nil)
        #expect(m.interruptions.count == 1)
    }

    @Test("failing writes read as write_failed")
    func writeFailures() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.fault(atMs: 1100)
        var t = writing(first: 500, last: 1000)
        t.lastError = "disk full"
        #expect(m.tick(nowMs: 5000, telemetry: t) == .restart(attempt: 1, delayMs: 0))
        #expect(m.interruptions[0].reason == "write_failed")
    }

    // MARK: route events

    @Test("a route event alone doesn't restart a track that keeps writing")
    func routeEventHealthy() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.routeEvent(atMs: 2000)
        #expect(m.state == .suspect)
        #expect(m.tick(nowMs: 2900, telemetry: writing(first: 500, last: 2800)) == nil)
        #expect(m.state == .healthy)
        #expect(m.interruptions.isEmpty)
    }

    @Test("a route event with stalled callbacks restarts after the debounce")
    func routeEventStalled() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.routeEvent(atMs: 2000)
        let stalled = writing(first: 500, last: 1000)
        #expect(m.tick(nowMs: 2500, telemetry: stalled) == nil)
        #expect(m.tick(nowMs: 5000, telemetry: stalled) == .restart(attempt: 1, delayMs: 0))
        #expect(m.interruptions[0].reason == "route_change")
    }

    @Test("a burst of route events is debounced from its last event")
    func routeBurst() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.routeEvent(atMs: 2000)
        m.routeEvent(atMs: 2400)
        m.routeEvent(atMs: 2600)
        let stalled = writing(first: 500, last: 1000)
        #expect(m.tick(nowMs: 3000, telemetry: stalled) == nil)
        #expect(m.tick(nowMs: 4100, telemetry: stalled) != nil)
        #expect(m.interruptions.count == 1)
    }

    @Test("a device change restarts even a track that keeps writing")
    func deviceChangeForces() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.deviceChanged(atMs: 2000, reason: "input_device_changed")
        // Still writing (the old device), inside the debounce: nothing yet.
        #expect(m.tick(nowMs: 2500, telemetry: writing(first: 500, last: 2400)) == nil)
        #expect(m.tick(nowMs: 2800, telemetry: writing(first: 500, last: 2700)) == .restart(attempt: 1, delayMs: 0))
        #expect(m.interruptions[0].reason == "input_device_changed")
    }

    @Test("a device change in a burst of route events keeps its reason and still forces")
    func deviceChangeInBurst() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.deviceChanged(atMs: 2000, reason: "input_device_changed")
        m.routeEvent(atMs: 2200, reason: "engine_reconfigured")
        #expect(m.tick(nowMs: 2900, telemetry: writing(first: 500, last: 2850)) == nil)
        #expect(m.tick(nowMs: 3000, telemetry: writing(first: 500, last: 2950)) == .restart(attempt: 1, delayMs: 0))
        #expect(m.interruptions[0].reason == "input_device_changed")
    }

    // MARK: recovery

    @Test("recovery is confirmed only after the stability window")
    func stabilityWindow() {
        var m = stalledOnce()
        m.restartSucceeded(atMs: 5100)
        #expect(m.tick(nowMs: 8000, telemetry: writing(first: 5300, last: 7900)) == nil)
        #expect(m.state == .recovering)
        #expect(m.tick(nowMs: 10400, telemetry: writing(first: 5300, last: 10300)) == nil)
        #expect(m.state == .healthy)
        #expect(m.didRecover)
        #expect(m.interruptions[0].recoveredMs == 5300)
        #expect(m.interruptions[0].attempts == 1)
    }

    @Test("failed restarts follow the retry schedule, then degrade once")
    func retrySchedule() {
        var m = stalledOnce()
        #expect(m.restartFailed(atMs: 5100, error: "no device") == .restart(attempt: 2, delayMs: 500))
        #expect(m.restartFailed(atMs: 5700, error: "no device") == .restart(attempt: 3, delayMs: 2000))
        #expect(m.restartFailed(atMs: 7800, error: "no device") == .declareDegraded)
        #expect(m.state == .degraded)
        #expect(m.interruptions[0].attempts == 3)
        #expect(m.interruptions[0].error == "no device")
        #expect(m.tick(nowMs: 9000, telemetry: TrackTelemetry()) == nil)
    }

    @Test("a degraded track tries again slowly, and says so only once")
    func degradedSlowRetry() {
        var m = stalledOnce()
        _ = m.restartFailed(atMs: 5100, error: "x")
        _ = m.restartFailed(atMs: 5700, error: "x")
        #expect(m.restartFailed(atMs: 7800, error: "x") == .declareDegraded)
        #expect(m.tick(nowMs: 37_000, telemetry: TrackTelemetry()) == nil)
        #expect(m.tick(nowMs: 37_800, telemetry: TrackTelemetry()) == .restart(attempt: 4, delayMs: 0))
        // While that attempt is in flight, nothing else.
        #expect(m.tick(nowMs: 38_000, telemetry: TrackTelemetry()) == nil)
        // It fails: back to degraded, quietly.
        #expect(m.restartFailed(atMs: 38_100, error: "x") == nil)
        #expect(m.state == .degraded)
    }

    @Test("a route event wakes a degraded track up early")
    func degradedRouteEvent() {
        var m = stalledOnce()
        _ = m.restartFailed(atMs: 5100, error: "x")
        _ = m.restartFailed(atMs: 5700, error: "x")
        _ = m.restartFailed(atMs: 7800, error: "x")
        m.routeEvent(atMs: 10_000)
        #expect(m.tick(nowMs: 10_500, telemetry: TrackTelemetry()) == nil)
        #expect(m.tick(nowMs: 10_800, telemetry: TrackTelemetry()) == .restart(attempt: 4, delayMs: 0))
    }

    @Test("a degraded track that comes back is recovered")
    func degradedComesBack() {
        var m = stalledOnce()
        _ = m.restartFailed(atMs: 5100, error: "x")
        _ = m.restartFailed(atMs: 5700, error: "x")
        _ = m.restartFailed(atMs: 7800, error: "x")
        _ = m.tick(nowMs: 37_800, telemetry: TrackTelemetry())
        m.restartSucceeded(atMs: 37_900)
        #expect(m.state == .recovering)
        #expect(m.tick(nowMs: 43_100, telemetry: writing(first: 38_000, last: 43_000)) == nil)
        #expect(m.state == .healthy)
        #expect(m.interruptions[0].recoveredMs == 38_000)
        let t = writing(first: 38_000, last: 50_000)
        #expect(m.finalize(stopMs: 50_500, telemetry: t, lastBufferEndMs: 50_000) == .recovered)
    }

    @Test("a stall while stabilizing spends another attempt")
    func stallWhileStabilizing() {
        var m = stalledOnce()
        m.restartSucceeded(atMs: 5100)
        #expect(m.tick(nowMs: 10_000, telemetry: writing(first: 5300, last: 6000)) == .restart(attempt: 2, delayMs: 500))
    }

    @Test("a device change while stabilizing restarts again after the debounce")
    func deviceChangeWhileStabilizing() {
        var m = stalledOnce()
        m.restartSucceeded(atMs: 5100)
        m.deviceChanged(atMs: 6000, reason: "tap_format_changed")
        #expect(m.tick(nowMs: 6500, telemetry: writing(first: 5300, last: 6400)) == nil)
        #expect(m.tick(nowMs: 6800, telemetry: writing(first: 5300, last: 6700)) == .restart(attempt: 2, delayMs: 500))
        #expect(m.interruptions.count == 1)
    }

    @Test("a second incident gets a fresh retry budget")
    func freshBudget() {
        var m = stalledOnce()
        m.restartSucceeded(atMs: 5100)
        _ = m.tick(nowMs: 10_400, telemetry: writing(first: 5300, last: 10_300))
        #expect(m.state == .healthy)
        #expect(m.tick(nowMs: 15_000, telemetry: writing(first: 5300, last: 11_000)) == .restart(attempt: 1, delayMs: 0))
        #expect(m.interruptions.count == 2)
    }

    // MARK: stop

    @Test("a stopped machine issues nothing")
    func stopped() {
        var m = machine()
        _ = m.tick(nowMs: 1000, telemetry: writing(first: 500, last: 900))
        m.stopped()
        #expect(m.tick(nowMs: 20_000, telemetry: TrackTelemetry()) == nil)
    }

    @Test("writing up to the stop is complete")
    func complete() {
        var m = machine()
        let t = writing(first: 500, last: 9000)
        _ = m.tick(nowMs: 1000, telemetry: t)
        #expect(m.finalize(stopMs: 10_000, telemetry: t, lastBufferEndMs: 9000) == .complete)
    }

    @Test("a long silent tail before the stop is incomplete")
    func longTail() {
        var m = machine()
        let t = writing(first: 500, last: 5000)
        _ = m.tick(nowMs: 1000, telemetry: t)
        #expect(m.finalize(stopMs: 10_000, telemetry: t, lastBufferEndMs: 5000) == .incomplete)
    }

    @Test("a recovered track keeps the evidence of its interruption")
    func recovered() {
        var m = stalledOnce()
        m.restartSucceeded(atMs: 5100)
        let t = writing(first: 5300, last: 11_900)
        _ = m.tick(nowMs: 10_400, telemetry: t)
        #expect(m.finalize(stopMs: 12_000, telemetry: t, lastBufferEndMs: 11_900) == .recovered)
        #expect(m.interruptions[0].recoveredMs == 5300)
    }

    @Test("stopping inside the stability window counts as recovered if the new segment was writing")
    func stopWhileStabilizing() {
        var m = stalledOnce()
        m.restartSucceeded(atMs: 5100)
        let t = writing(first: 5300, last: 6900)
        #expect(m.finalize(stopMs: 7000, telemetry: t, lastBufferEndMs: 6900) == .recovered)
    }

    @Test("a track degraded at the stop is incomplete")
    func degradedIncomplete() {
        var m = stalledOnce()
        _ = m.restartFailed(atMs: 5100, error: "x")
        _ = m.restartFailed(atMs: 5700, error: "x")
        _ = m.restartFailed(atMs: 7800, error: "x")
        #expect(m.finalize(stopMs: 9000, telemetry: TrackTelemetry(), lastBufferEndMs: 1000) == .incomplete)
    }
}

@Suite("segment files")
struct SegmentFileTests {
    @Test("the first segment keeps the old name, later ones are numbered")
    func names() {
        #expect(CaptureTrack.mic.segmentFile(index: 1) == "mic.caf")
        #expect(CaptureTrack.system.segmentFile(index: 2) == "system-002.caf")
        #expect(CaptureTrack.mic.segmentFile(index: 12) == "mic-012.caf")
    }

    @Test("file names parse back to their track and index")
    func parse() {
        let first = CaptureTrack.segment(ofFile: "mic.caf")
        #expect(first?.track == .mic && first?.index == 1)
        let third = CaptureTrack.segment(ofFile: "system-003.caf")
        #expect(third?.track == .system && third?.index == 3)
        #expect(CaptureTrack.segment(ofFile: "mic-1.caf") == nil)
        #expect(CaptureTrack.segment(ofFile: "mic-001.caf") == nil)
        #expect(CaptureTrack.segment(ofFile: ".mic.caf.compacting.caf") == nil)
        #expect(CaptureTrack.segment(ofFile: "transcript.json") == nil)
    }
}

@Suite("sessions with segments")
struct SegmentRecoveryTests {
    @Test("without meta.json, every segment on disk is recovered in track then segment order")
    func recoveredFromListing() {
        let meta = SessionMeta.recovered(files: [
            "transcript.md", "system.caf", "mic-002.caf", "mic.caf", "mic-010.caf", "meta.json",
        ])
        #expect(meta.tracks.map(\.file) == ["mic.caf", "mic-002.caf", "mic-010.caf", "system.caf"])
        #expect(meta.status == .recording)
    }

    @Test("a track with no segments listed yet falls back to its file")
    func unlistedTrack() throws {
        let json = """
        {"status": "recording", "files": {"mic": "mic.caf", "system": "system.caf"},
         "segments": {"mic": [{"file": "mic.caf", "start_offset_ms": 0}], "system": []}}
        """
        let meta = try SessionMeta.parse(Data(json.utf8), source: URL(fileURLWithPath: "/tmp/meta.json"))
        #expect(meta.tracks.map(\.file) == ["mic.caf", "system.caf"])
    }
}

@Suite("capture layout")
struct CaptureLayoutTests {
    /// 1 ns per tick, so host values read as nanoseconds.
    private let tick = 1e-9

    private func segment(_ track: CaptureTrack, _ file: String, firstMs: Int?, endMs: Int?, frames: Int64 = 48_000) -> CaptureSegment {
        CaptureSegment(
            track: track,
            file: file,
            firstHostTime: firstMs.map { UInt64(1_000_000_000 + $0 * 1_000_000) },
            endHostTime: endMs.map { UInt64(1_000_000_000 + $0 * 1_000_000) },
            nominalRate: 48_000,
            measuredRate: 48_001,
            frames: firstMs == nil ? 0 : frames
        )
    }

    @Test("segments share one timeline whose zero is the earliest first buffer")
    func timeline() throws {
        let fields = CaptureLayout.metaFields([
            segment(.system, "system.caf", firstMs: 0, endMs: 30_000),
            segment(.mic, "mic.caf", firstMs: 40, endMs: 10_000),
            segment(.mic, "mic-002.caf", firstMs: 12_500, endMs: 30_000),
        ], secondsPerHostTick: tick)
        let segments = try #require(fields["segments"] as? [String: [[String: Any]]])
        #expect(segments["mic"]?.map { $0["file"] as? String } == ["mic.caf", "mic-002.caf"])
        #expect(segments["mic"]?.map { $0["start_offset_ms"] as? Int } == [40, 12_500])
        #expect(segments["mic"]?.last?["end_offset_ms"] as? Int == 30_000)
        #expect((fields["start_offset_ms"] as? [String: Int]) == ["mic": 40, "system": 0])
        #expect((fields["files"] as? [String: String]) == ["mic": "mic.caf", "system": "system.caf"])
    }

    @Test("a segment that never got a buffer is not listed, and a track with none keeps its file")
    func emptySegments() throws {
        let fields = CaptureLayout.metaFields([
            segment(.system, "system.caf", firstMs: nil, endMs: nil),
            segment(.mic, "mic.caf", firstMs: 0, endMs: 5000),
            segment(.mic, "mic-002.caf", firstMs: nil, endMs: nil),
        ], secondsPerHostTick: tick)
        let segments = try #require(fields["segments"] as? [String: [[String: Any]]])
        #expect(segments["mic"]?.count == 1)
        #expect(segments["system"]?.isEmpty == true)
        #expect((fields["files"] as? [String: String])?["system"] == "system.caf")
    }

    @Test("what metaFields writes, SessionMeta reads back as one track per segment")
    func roundTrip() throws {
        var fields = CaptureLayout.metaFields([
            segment(.system, "system.caf", firstMs: 0, endMs: 30_000),
            segment(.mic, "mic.caf", firstMs: 40, endMs: 10_000),
            segment(.mic, "mic-002.caf", firstMs: 12_500, endMs: 30_000),
        ], secondsPerHostTick: tick)
        fields["status"] = "finished"
        fields["track_status"] = ["mic": "recovered", "system": "complete"]
        let data = try JSONSerialization.data(withJSONObject: fields)
        let meta = try SessionMeta.parse(data, source: URL(fileURLWithPath: "/tmp/meta.json"))
        #expect(meta.tracks.map(\.file) == ["mic.caf", "mic-002.caf", "system.caf"])
        #expect(meta.tracks.map(\.offsetMs) == [40, 12_500, 0])
        #expect(meta.tracks.map(\.speaker) == ["me", "me", "them"])
        #expect(abs(meta.tracks[1].rateScale - 48_000.0 / 48_001.0) < 1e-9)
        #expect(meta.trackStatus == [.mic: .recovered, .system: .complete])
    }

    @Test("interruptions are placed on the same timeline")
    func interruptions() {
        let value = CaptureLayout.interruptionsValue(
            [.mic: [Interruption(detectedMs: 11_200, recoveredMs: 12_700, reason: "input_device_changed", attempts: 1)]],
            originMs: 200
        )
        #expect(value["mic"]?.first?["detected_ms"] as? Int == 11_000)
        #expect(value["mic"]?.first?["recovered_ms"] as? Int == 12_500)
        #expect(value["system"]?.isEmpty == true)
    }
}
