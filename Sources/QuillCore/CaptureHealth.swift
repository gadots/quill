import Foundation

// Capture health for one track (#8): when a device change, Bluetooth route
// churn or sleep stops a track's callbacks, notice it and restart the track
// into a new numbered segment instead of recording nothing for the rest of
// the meeting while the menu bar says all is well.
//
// Ported from upstream humanitas-labs/quill 8c46659 (MIT, Andrew Jones), which
// found the bug: AirPods churn silently stopped the mic 28 minutes into a
// 36-minute meeting. The design (a pure per-track reducer fed by recorder
// events and a one-second watchdog, numbered segments, a bounded retry
// schedule, a stability window) is upstream's. What differs here:
//
// - It lives in QuillCore, so it is unit-tested with the rest of the logic.
// - A device change can *force* a restart (`deviceChanged`), not just make the
//   track suspect: when the default input moves to AirPods, an engine still
//   running on the old device is healthy by every callback measure and still
//   records the wrong thing.
// - Degraded is not the end. Upstream stopped trying once the retry budget ran
//   out; in an hour-long meeting a device that comes back later should be
//   recorded, so a degraded track keeps trying at a slow pace and on every
//   route event.
// - No exact-silence diagnostic: #6's `SilenceMonitor` already does that job,
//   against the other track.
//
// Everything is milliseconds on one session clock, as plain integers, so
// every transition is testable without audio hardware or real time.

/// Every timing threshold the health machinery uses, in one value so tests can
/// substitute their own.
public struct CapturePolicy: Sendable, Equatable {
    /// Grace after a segment starts before missing callbacks count as a stall:
    /// building the engine or tap and the TCC check take real time.
    public var startupGraceMs = 5000
    /// A track whose last successful write is older than this is stalled. Far
    /// above the ~85 ms callback cadence, small next to a meeting.
    public var staleThresholdMs = 3000
    /// One physical change (AirPods connecting) emits a burst of route and
    /// configuration notifications; act once the burst has settled.
    public var routeDebounceMs = 750
    /// Delay before each restart attempt of one episode; the count is the
    /// budget before the track is declared degraded.
    public var retryDelaysMs = [0, 500, 2000]
    /// A replacement segment must write this long before the episode counts
    /// as recovered and the budget resets.
    public var stabilityWindowMs = 5000
    /// Gap allowed between the last written audio and the stop before the
    /// track is marked incomplete.
    public var finalTailToleranceMs = 3000
    /// How often a degraded track tries again. A route event (a device
    /// appearing) also triggers a try straight away.
    public var degradedRetryMs = 30_000

    public init() {}

    public static let production = CapturePolicy()
}

/// Live state of one track.
public enum CaptureState: String, Sendable, Equatable {
    case starting
    case healthy
    /// A route event arrived; deciding once the burst settles.
    case suspect
    /// Restarting, or waiting for a restarted segment to prove stable.
    case recovering
    /// The retry budget ran out. Still tries again, slowly.
    case degraded
    case stopped
}

/// How a track ended, for meta.json. A recovered track is usable but never
/// presented as uninterrupted.
public enum TrackStatus: String, Sendable, Equatable {
    case complete
    case recovered
    case incomplete

    public var severity: Int {
        switch self {
        case .complete: return 0
        case .recovered: return 1
        case .incomplete: return 2
        }
    }
}

/// One detected interruption of a track.
public struct Interruption: Sendable, Equatable {
    public var detectedMs: Int
    /// When the replacement segment's first buffer was written; nil while
    /// unrecovered.
    public var recoveredMs: Int?
    public var reason: String
    public var attempts: Int
    public var error: String?

    public init(detectedMs: Int, recoveredMs: Int? = nil, reason: String, attempts: Int, error: String? = nil) {
        self.detectedMs = detectedMs
        self.recoveredMs = recoveredMs
        self.reason = reason
        self.attempts = attempts
        self.error = error
    }
}

/// What the watchdog reads off the current segment each tick.
public struct TrackTelemetry: Sendable, Equatable {
    /// Session-clock time of the current segment's first and latest
    /// successful write.
    public var firstWriteMs: Int?
    public var lastWriteMs: Int?
    /// Session-clock end of the latest audio written, by the buffers' own
    /// stamps.
    public var lastBufferEndMs: Int?
    public var lastError: String?

    public init(firstWriteMs: Int? = nil, lastWriteMs: Int? = nil, lastBufferEndMs: Int? = nil, lastError: String? = nil) {
        self.firstWriteMs = firstWriteMs
        self.lastWriteMs = lastWriteMs
        self.lastBufferEndMs = lastBufferEndMs
        self.lastError = lastError
    }
}

/// Pure per-track health state machine. The session feeds it recorder events
/// and a tick per second; it returns what to do. No I/O, no references.
public struct TrackHealthMachine: Sendable {
    public enum Command: Sendable, Equatable {
        /// Close the current segment and start the next one after `delayMs`.
        /// `attempt` is 1-based within the episode.
        case restart(attempt: Int, delayMs: Int)
        /// The budget ran out. Issued once per episode, so the user is told
        /// once; slow retries follow as `.restart`.
        case declareDegraded
    }

    public let track: CaptureTrack
    public let policy: CapturePolicy

    public private(set) var state: CaptureState = .starting
    public private(set) var interruptions: [Interruption] = []
    public var didRecover: Bool { interruptions.contains { $0.recoveredMs != nil } }

    private var segmentStartMs: Int
    /// Last route event of a burst awaiting its debounce.
    private var suspectSinceMs: Int?
    /// Why the track is suspect, and whether the event forces a restart even
    /// if callbacks continue.
    private var suspectReason = "route_change"
    private var suspectForces = false
    /// Attempts made in the open episode.
    private var episodeAttempts = 0
    /// Set once a restart succeeded: recovery is confirmed only after the new
    /// segment has written for the stability window.
    private var stabilizingSinceMs: Int?
    /// Between issuing a restart and hearing how it went, so ticks can't start
    /// a second one.
    private var restartInFlight = false
    /// The open episode already ran out of budget; a failed slow retry goes
    /// back to degraded rather than spending a fresh budget.
    private var exhausted = false
    private var nextDegradedTryMs: Int?

    public init(track: CaptureTrack, policy: CapturePolicy = .production, startMs: Int) {
        self.track = track
        self.policy = policy
        self.segmentStartMs = startMs
    }

    // MARK: - events

    /// A route or configuration notification that may or may not have stopped
    /// the track. Restarts only if callbacks have actually stopped once the
    /// burst settles.
    public mutating func routeEvent(atMs now: Int, reason: String = "route_change") {
        suspect(atMs: now, reason: reason, forces: false)
    }

    /// A change that makes the current segment wrong even if it keeps
    /// writing: the default device moved, the tap's format changed, the engine
    /// stopped. Restarts once the burst settles.
    public mutating func deviceChanged(atMs now: Int, reason: String) {
        suspect(atMs: now, reason: reason, forces: true)
    }

    /// A write failed. Evaluated on the next tick: if writes keep failing the
    /// track goes stale and restarts.
    public mutating func fault(atMs now: Int) {
        guard state == .healthy || state == .starting || state == .suspect else { return }
        if suspectSinceMs == nil || !suspectForces {
            suspectSinceMs = now - policy.routeDebounceMs
            suspectReason = "write_failed"
        }
        if state == .healthy { state = .suspect }
    }

    private mutating func suspect(atMs now: Int, reason: String, forces: Bool) {
        switch state {
        case .starting, .healthy, .suspect:
            suspectSinceMs = now
            if forces || !suspectForces {
                suspectReason = reason
                suspectForces = suspectForces || forces
            }
            if state == .healthy { state = .suspect }
        case .recovering:
            // The replacement segment may be on the device that just went
            // away: restart it once the burst settles, as another attempt.
            guard forces, stabilizingSinceMs != nil, !restartInFlight else { return }
            suspectSinceMs = now
            suspectForces = true
            suspectReason = reason
        case .degraded:
            // A device appeared or moved: try now rather than in 30 s.
            guard !restartInFlight else { return }
            nextDegradedTryMs = now + policy.routeDebounceMs
        case .stopped:
            return
        }
    }

    // MARK: - watchdog

    /// Reduce elapsed time and telemetry into at most one command. Call once
    /// a second with the current segment's telemetry.
    public mutating func tick(nowMs now: Int, telemetry: TrackTelemetry) -> Command? {
        switch state {
        case .starting, .healthy, .suspect:
            return tickLive(nowMs: now, telemetry: telemetry)
        case .recovering:
            return tickRecovering(nowMs: now, telemetry: telemetry)
        case .degraded:
            guard !restartInFlight, let due = nextDegradedTryMs, now >= due else { return nil }
            nextDegradedTryMs = nil
            restartInFlight = true
            episodeAttempts += 1
            let attempt = episodeAttempts
            updateOpen { $0.attempts = attempt }
            return .restart(attempt: attempt, delayMs: 0)
        case .stopped:
            return nil
        }
    }

    /// The session started the next segment.
    public mutating func restartSucceeded(atMs now: Int) {
        guard state == .recovering || state == .degraded else { return }
        restartInFlight = false
        state = .recovering
        segmentStartMs = now
        stabilizingSinceMs = now
        nextDegradedTryMs = nil
    }

    /// A restart failed before capture began.
    public mutating func restartFailed(atMs now: Int, error: String) -> Command? {
        guard state == .recovering || state == .degraded else { return nil }
        restartInFlight = false
        updateOpen { $0.error = error }
        return nextAttemptOrDegrade(nowMs: now)
    }

    public mutating func stopped() {
        state = .stopped
    }

    /// Close the machine at stop and say how the track went.
    /// `lastBufferEndMs` spans all of the track's segments.
    public mutating func finalize(stopMs: Int, telemetry: TrackTelemetry, lastBufferEndMs: Int?) -> TrackStatus {
        let wasDegraded = state == .degraded && !restartInFlight
        state = .stopped
        // A restart still inside its stability window counts as recovered if
        // its segment was actually writing up to the stop.
        if !wasDegraded, hasOpenInterruption, let first = telemetry.firstWriteMs,
           within(stopMs, of: telemetry.lastBufferEndMs) {
            closeEpisode(recoveredAtMs: first)
        }
        guard !wasDegraded, !hasOpenInterruption,
              within(stopMs, of: lastBufferEndMs)
        else { return .incomplete }
        return interruptions.isEmpty ? .complete : .recovered
    }

    // MARK: -

    private var hasOpenInterruption: Bool {
        interruptions.contains { $0.recoveredMs == nil }
    }

    private func within(_ stopMs: Int, of lastEndMs: Int?) -> Bool {
        guard let lastEndMs else { return false }
        return stopMs - lastEndMs <= policy.finalTailToleranceMs
    }

    private func isStale(nowMs now: Int, telemetry: TrackTelemetry) -> Bool {
        if let last = telemetry.lastWriteMs { return now - last > policy.staleThresholdMs }
        return now - segmentStartMs > policy.startupGraceMs
    }

    private mutating func tickLive(nowMs now: Int, telemetry: TrackTelemetry) -> Command? {
        if state == .starting, telemetry.firstWriteMs != nil {
            state = .healthy
        }
        if let since = suspectSinceMs {
            guard now - since >= policy.routeDebounceMs else { return nil }
            let forces = suspectForces
            let reason = suspectReason
            clearSuspect()
            if forces || isStale(nowMs: now, telemetry: telemetry) {
                return openEpisode(nowMs: now, reason: reason)
            }
            state = telemetry.firstWriteMs == nil ? .starting : .healthy
            return nil
        }
        if isStale(nowMs: now, telemetry: telemetry) {
            let reason = telemetry.firstWriteMs == nil
                ? "no_audio"
                : (telemetry.lastError != nil ? "write_failed" : "callback_stalled")
            return openEpisode(nowMs: now, reason: reason)
        }
        return nil
    }

    private mutating func tickRecovering(nowMs now: Int, telemetry: TrackTelemetry) -> Command? {
        guard !restartInFlight, let stabilizing = stabilizingSinceMs else { return nil }
        if let since = suspectSinceMs {
            guard now - since >= policy.routeDebounceMs else { return nil }
            clearSuspect()
            stabilizingSinceMs = nil
            return nextAttemptOrDegrade(nowMs: now)
        }
        if isStale(nowMs: now, telemetry: telemetry) {
            stabilizingSinceMs = nil
            return nextAttemptOrDegrade(nowMs: now)
        }
        if let first = telemetry.firstWriteMs, now - max(first, stabilizing) >= policy.stabilityWindowMs {
            stabilizingSinceMs = nil
            closeEpisode(recoveredAtMs: first)
            state = .healthy
        }
        return nil
    }

    private mutating func clearSuspect() {
        suspectSinceMs = nil
        suspectForces = false
        suspectReason = "route_change"
    }

    private mutating func openEpisode(nowMs now: Int, reason: String) -> Command {
        state = .recovering
        episodeAttempts = 1
        exhausted = false
        restartInFlight = true
        interruptions.append(Interruption(detectedMs: now, reason: reason, attempts: 1))
        return .restart(attempt: 1, delayMs: policy.retryDelaysMs.first ?? 0)
    }

    private mutating func nextAttemptOrDegrade(nowMs now: Int) -> Command? {
        if exhausted || episodeAttempts >= policy.retryDelaysMs.count {
            let first = !exhausted
            exhausted = true
            state = .degraded
            nextDegradedTryMs = now + policy.degradedRetryMs
            return first ? .declareDegraded : nil
        }
        let delay = policy.retryDelaysMs[episodeAttempts]
        episodeAttempts += 1
        let attempt = episodeAttempts
        restartInFlight = true
        state = .recovering
        updateOpen { $0.attempts = attempt }
        return .restart(attempt: attempt, delayMs: delay)
    }

    private mutating func closeEpisode(recoveredAtMs: Int) {
        episodeAttempts = 0
        exhausted = false
        updateOpen { $0.recoveredMs = recoveredAtMs }
    }

    private mutating func updateOpen(_ change: (inout Interruption) -> Void) {
        guard var open = interruptions.last, open.recoveredMs == nil else { return }
        change(&open)
        interruptions[interruptions.count - 1] = open
    }
}

extension CaptureTrack {
    /// File name of the track's `index`-th segment, 1-based: the first keeps
    /// the name every older session used ("mic.caf"), later ones are
    /// numbered ("mic-002.caf").
    public func segmentFile(index: Int) -> String {
        index <= 1 ? "\(rawValue).caf" : String(format: "%@-%03d.caf", rawValue, index)
    }

    /// The inverse of `segmentFile`: which track and segment a file name is,
    /// or nil if it is neither.
    public static func segment(ofFile name: String) -> (track: CaptureTrack, index: Int)? {
        guard name.hasSuffix(".caf") else { return nil }
        let stem = String(name.dropLast(4))
        for track in CaptureTrack.allCases {
            if stem == track.rawValue { return (track, 1) }
            let prefix = track.rawValue + "-"
            if stem.hasPrefix(prefix) {
                let digits = stem.dropFirst(prefix.count)
                if digits.count == 3, digits.allSatisfy(\.isASCIIDigit), let n = Int(digits), n >= 2 {
                    return (track, n)
                }
            }
        }
        return nil
    }

    /// Speaker label the transcript uses for this track.
    public var speaker: String { self == .mic ? "me" : "them" }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
