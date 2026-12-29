import AppKit
import Foundation
import QuillCore

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic = you, system = them) plus meta.json. Tracks are separate on purpose —
/// speech models do better on clean single-source audio, and two tracks give
/// free two-party diarization.
///
/// The session also owns each track's health (#8, after upstream 8c46659): a
/// `TrackHealthMachine` per track, fed by recorder events (device and route
/// changes, write failures, waking from sleep) and a one-second watchdog over
/// the segment's telemetry. A track that stops is restarted on the current
/// device into a new numbered segment (`mic-002.caf`); audio already written
/// is never reopened. meta.json lists every segment on one timeline and says
/// whether each track ran complete, recovered or incomplete, so the
/// transcript merges the segments with the gap between them preserved.
@MainActor
final class RecordingSession {
    /// What the menu bar shows about capture health.
    struct CaptureStatus: Equatable {
        var recovering: Set<CaptureTrack> = []
        var degraded: Set<CaptureTrack> = []
        static let healthy = CaptureStatus()
    }

    let dir: URL
    let startedAt = Date()

    /// Live levels and the silent-track check for both tracks (#6). Set its
    /// `onEvent` before `start` to hear about a track going silent.
    let levels: LevelMonitor

    /// Fired when the capture status changes.
    var onStatus: ((CaptureStatus) -> Void)?
    /// Fired once per episode in which a track's restarts all failed.
    var onDegraded: ((CaptureTrack) -> Void)?
    private(set) var status = CaptureStatus.healthy

    private final class Track {
        let recorder: any TrackRecorder
        var machine: TrackHealthMachine?
        /// Segments already closed, in order.
        var closed: [CaptureSegment] = []
        var index = 1
        var pendingRestart: (dueMs: Int, attempt: Int)?
        init(_ recorder: any TrackRecorder) { self.recorder = recorder }

        var track: CaptureTrack { recorder.track }
    }

    private let policy: CapturePolicy
    /// System first: its TCC prompt and tap construction are the likelier
    /// startup failures, and the mic is cheaper to roll back.
    private let tracks: [Track]
    /// Time zero of the health machines' clock: when `start` was called.
    private let startHost = HostClock.now()
    private var watchdog: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var live = false
    /// Segments with audio already written into the "recording" meta.json, so
    /// a crash mid-meeting can still place each one on the timeline.
    private var persistedAudioSegments = 0

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (yyyy.MM.dd-HHmm, suffixed on
    /// collision) without starting capture yet. `silenceAlertSeconds`, `mute`
    /// and `policy` exist for the self-test, which can't wait a minute or
    /// revoke a permission on a CI runner; the daemon uses the defaults.
    init(
        root: URL,
        silenceAlertSeconds: Double = SilenceMonitor.defaultAlertSeconds,
        mute: CaptureTrack? = nil,
        policy: CapturePolicy = .production
    ) throws {
        levels = LevelMonitor(alertSeconds: silenceAlertSeconds)
        self.policy = policy

        let base = Self.folderFormat.string(from: startedAt)
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate

        let recorders: [any TrackRecorder] = [SystemAudioRecorder(), MicRecorder()]
        for recorder in recorders {
            recorder.levels = levels
            recorder.muted = mute == recorder.track
        }
        tracks = recorders.map(Track.init)
    }

    /// Start both tracks. If one fails to start, whatever started is torn
    /// down so we never run half a session silently. Once live, one track's
    /// failure never stops the other: it recovers on its own.
    func start() throws {
        var started: [Track] = []
        for track in tracks {
            do {
                try startSegment(track)
                started.append(track)
            } catch {
                for other in started { _ = other.recorder.stop() }
                throw error
            }
        }
        live = true
        // Mark the session as live before any audio is captured. Until this
        // existed, meta.json was written only on a clean stop, so a session cut
        // short by a crash or power loss left audio on disk that resumePending
        // would never look at again.
        writeRecordingMeta()
        startWatchdog()
        // Sleep stops every callback; the watchdog notices on wake anyway, but
        // a wake is a route event in its own right (devices come back in a
        // different order), so let the machines debounce it.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.live else { return }
                FileHandle.standardError.write(Data("woke from sleep — checking both tracks\n".utf8))
                let now = self.nowMs()
                for track in self.tracks { track.machine?.routeEvent(atMs: now, reason: "wake") }
            }
        }
    }

    /// Stop both tracks and write the final meta.json. The watchdog and any
    /// pending restart are cancelled first, so a delayed retry can never start
    /// a recorder after the session ended.
    func stop() {
        guard live else { return }
        live = false
        watchdog?.invalidate()
        watchdog = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }

        let stopMs = nowMs()
        var statuses: [String: String] = [:]
        var interruptions: [CaptureTrack: [Interruption]] = [:]
        for track in tracks {
            track.pendingRestart = nil
            track.machine?.stopped()
            let lastTelemetry = telemetry(track.recorder.current())
            if let segment = track.recorder.stop() { track.closed.append(segment) }
            let lastEnd = track.closed.compactMap(\.endHostTime).max().map(ms(at:))
            let result = track.machine?.finalize(stopMs: stopMs, telemetry: lastTelemetry, lastBufferEndMs: lastEnd)
                ?? .incomplete
            statuses[track.track.rawValue] = result.rawValue
            interruptions[track.track] = track.machine?.interruptions ?? []
        }

        let ended = Date()
        var meta: [String: Any] = [
            "status": SessionMeta.Status.finished.rawValue,
            "ended": ISO8601DateFormatter().string(from: ended),
            "duration_seconds": Int(ended.timeIntervalSince(startedAt)),
            // How each track went (#8): complete, recovered (it was
            // interrupted and came back) or incomplete (audio is missing).
            "track_status": statuses,
        ]
        meta.merge(captureFields()) { _, new in new }
        meta["interruptions"] = CaptureLayout.interruptionsValue(interruptions, originMs: originMs())
        // Stretches where a track was silent for at least the alert time,
        // and whether the user was warned (#6). A muted system track from a
        // permission problem shows up here even if nobody saw the alert.
        meta["silent_stretches"] = SilenceMonitor.metaValue(levels.finish())
        meta["silence_alert_seconds"] = levels.alertSeconds

        writeMeta(meta)
        for track in tracks where track.closed.count > 1 || statuses[track.track.rawValue] != "complete" {
            FileHandle.standardError.write(Data(
                "\(track.track.rawValue): \(statuses[track.track.rawValue] ?? "?"), \(track.closed.count) segment(s)\n".utf8
            ))
        }
    }

    /// Self-test only: act as if `track`'s device changed, to drive the whole
    /// restart path on a runner where nothing can be unplugged.
    func simulateDeviceChange(_ track: CaptureTrack) {
        handle(.deviceChanged("selftest"), on: track)
    }

    // MARK: - watchdog

    private func startWatchdog() {
        // In the common modes: the default mode stops firing while the user
        // holds the menu open, which would blind the watchdog.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    /// One watchdog pass.
    private func tick() {
        guard live else { return }
        let now = nowMs()
        for track in tracks {
            if let pending = track.pendingRestart, now >= pending.dueMs {
                track.pendingRestart = nil
                performRestart(track)
            }
            guard track.machine != nil else { continue }
            let current = telemetry(track.recorder.current())
            if let command = track.machine!.tick(nowMs: now, telemetry: current) {
                execute(command, on: track)
            }
        }
        persistNewSegments()
        publishStatus()
    }

    private func handle(_ event: RecorderEvent, on kind: CaptureTrack) {
        guard live, let track = tracks.first(where: { $0.track == kind }), track.machine != nil else { return }
        let now = nowMs()
        switch event {
        case .route(let reason):
            track.machine!.routeEvent(atMs: now, reason: reason)
        case .deviceChanged(let reason):
            track.machine!.deviceChanged(atMs: now, reason: reason)
        case .writeFailed:
            track.machine!.fault(atMs: now)
        }
        publishStatus()
    }

    private func execute(_ command: TrackHealthMachine.Command, on track: Track) {
        switch command {
        case .restart(let attempt, let delayMs):
            if delayMs <= 0 {
                performRestart(track)
            } else {
                track.pendingRestart = (dueMs: nowMs() + delayMs, attempt: attempt)
            }
        case .declareDegraded:
            FileHandle.standardError.write(Data(
                "\(track.track.rawValue): capture lost — restarts failed, retrying every \(policy.degradedRetryMs / 1000) s\n".utf8
            ))
            onDegraded?(track.track)
        }
    }

    /// Close the current segment, keeping whatever it captured, then start
    /// the next numbered one on whatever device is current now.
    private func performRestart(_ track: Track) {
        guard live else { return }
        if let segment = track.recorder.stop() { track.closed.append(segment) }
        track.index += 1
        let reason = track.machine?.interruptions.last?.reason ?? "?"
        FileHandle.standardError.write(Data(
            "\(track.track.rawValue): restarting into \(track.track.segmentFile(index: track.index)) (\(reason))\n".utf8
        ))
        do {
            try startSegment(track)
            track.machine?.restartSucceeded(atMs: nowMs())
        } catch {
            FileHandle.standardError.write(Data("\(track.track.rawValue): restart failed: \(error)\n".utf8))
            if let command = track.machine?.restartFailed(atMs: nowMs(), error: "\(error)") {
                execute(command, on: track)
            }
        }
        publishStatus()
    }

    /// Start the track's next numbered segment and, on first start, its
    /// health machine.
    private func startSegment(_ track: Track) throws {
        let kind = track.track
        track.recorder.onEvent = { [weak self] event in
            guard let self else { return }
            Task { @MainActor in self.handle(event, on: kind) }
        }
        try track.recorder.start(writingTo: dir.appendingPathComponent(kind.segmentFile(index: track.index)))
        if track.machine == nil {
            track.machine = TrackHealthMachine(track: kind, policy: policy, startMs: nowMs())
        }
    }

    // MARK: - status and metadata

    private func publishStatus() {
        var next = CaptureStatus()
        for track in tracks {
            switch track.machine?.state {
            case .recovering?: next.recovering.insert(track.track)
            case .degraded?: next.degraded.insert(track.track)
            default: break
            }
        }
        guard next != status else { return }
        status = next
        onStatus?(next)
    }

    /// Every segment so far, closed and running.
    private func allSegments() -> [CaptureSegment] {
        tracks.flatMap { track in track.closed + [track.recorder.current()?.segment].compactMap { $0 } }
    }

    private func captureFields() -> [String: Any] {
        CaptureLayout.metaFields(allSegments(), secondsPerHostTick: HostClock.secondsPerTick)
    }

    /// Rewrite the "recording" meta.json whenever another segment has its
    /// first audio. Without it, a crash after a restart would leave the new
    /// segment's offset unknown and its words misplaced in the transcript.
    private func persistNewSegments() {
        let count = allSegments().filter(\.hasAudio).count
        guard count > persistedAudioSegments else { return }
        persistedAudioSegments = count
        writeRecordingMeta()
    }

    private func writeRecordingMeta() {
        var meta = captureFields()
        meta["status"] = SessionMeta.Status.recording.rawValue
        writeMeta(meta)
    }

    private func telemetry(_ snapshot: SegmentWriter.Snapshot?) -> TrackTelemetry {
        guard let snapshot else { return TrackTelemetry() }
        return TrackTelemetry(
            firstWriteMs: snapshot.segment.firstHostTime.map(ms(at:)),
            lastWriteMs: snapshot.lastWriteHost.map(ms(at:)),
            lastBufferEndMs: snapshot.segment.endHostTime.map(ms(at:)),
            lastError: snapshot.lastError
        )
    }

    /// Milliseconds since `start` on the host clock: the health machines'
    /// clock. Host time, not `Date()`, so a wall-clock change mid-meeting
    /// can't move anything.
    private func nowMs() -> Int { ms(at: HostClock.now()) }

    private func ms(at host: UInt64) -> Int {
        Int((HostClock.seconds(from: startHost, to: host) * 1000).rounded())
    }

    /// Where meta.json's time zero (the first buffer) falls on the machines'
    /// clock.
    private func originMs() -> Int {
        CaptureLayout.origin(allSegments()).map(ms(at:)) ?? 0
    }

    /// Write meta.json with the fields every session always has, plus whatever
    /// the caller adds. Atomic, so a reader never sees a half-written file.
    private func writeMeta(_ extra: [String: Any]) {
        var meta: [String: Any] = [
            "started": ISO8601DateFormatter().string(from: startedAt),
            "files": ["mic": "mic.caf", "system": "system.caf"],
        ]
        meta.merge(extra) { _, new in new }

        guard let data = try? JSONSerialization.data(
            withJSONObject: meta,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        try? data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
    }
}
