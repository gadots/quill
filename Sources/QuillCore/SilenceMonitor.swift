import Foundation

/// The two capture tracks, by the names meta.json already uses for them.
public enum CaptureTrack: String, Sendable, CaseIterable, Comparable {
    case mic
    case system

    public static func < (a: CaptureTrack, b: CaptureTrack) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// Watches both tracks' window levels for the failure a recorder must never
/// keep quiet about (#6): one track delivering silence, or nothing at all,
/// while the other clearly has sound. A TCC permission reset after a rebuild,
/// a wrong input device and a dead tap all look like this, and before this
/// check they were only found once the meeting was over.
///
/// Time is counted in windows of `LevelMeter.windowSeconds` on each track's
/// own timeline. The two tracks start within tens of milliseconds of each
/// other, so comparing window counts across them is accurate to well under
/// a second, which is all a 60 s check needs.
public struct SilenceMonitor: Sendable {
    /// A window quieter than this is silent: −80 dBFS, the same line the
    /// self-test uses for a digitally silent track. Real room tone on any
    /// microphone sits far above it, so a quiet room never trips the alert;
    /// the zeroed buffers of a denied permission sit far below it.
    public static let silencePeak: Float = TrackLevels.digitalSilencePeak

    /// A window at least this loud has signal: −50 dBFS, above room tone and
    /// below the quietest speech a meeting carries.
    public static let signalPeak: Float = 0.003_162

    /// How long a track may stay silent while the other has signal before the
    /// alert fires. Long enough that a pause in conversation, or the far end
    /// listening while you talk, never trips it.
    public static let defaultAlertSeconds: Double = 60

    /// The other track counts as having signal when at least this share of
    /// the last `alertSeconds` of its windows did: 6 s out of 60. One cough
    /// or a notification sound doesn't count as a conversation.
    public static let otherSignalFraction: Double = 0.1

    /// A track whose windows fall this far behind the other's has stopped
    /// delivering audio at all, which counts as silence from where it stopped.
    /// Mic buffers arrive ~85 ms apart, so 2 s is far beyond normal jitter.
    public static let stallSeconds: Double = 2

    /// One continuous silent stretch of a track, in seconds from that track's
    /// start. `alerted` says whether the user was warned about it.
    public struct Stretch: Sendable, Equatable {
        public let track: CaptureTrack
        public let startSeconds: Double
        public let endSeconds: Double
        public let alerted: Bool

        public init(track: CaptureTrack, startSeconds: Double, endSeconds: Double, alerted: Bool) {
            self.track = track
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
            self.alerted = alerted
        }

        public var seconds: Double { endSeconds - startSeconds }
    }

    public enum Event: Sendable, Equatable {
        /// `track` has been silent since `sinceSeconds` while the other track
        /// had signal. Fires once per stretch.
        case silent(CaptureTrack, sinceSeconds: Double)
        /// An alerted track has sound again after `silentSeconds`.
        case resumed(CaptureTrack, silentSeconds: Double)
    }

    private struct TrackState: Sendable {
        var windows = 0
        /// signalPrefix[i] = windows with signal among the first i. One entry
        /// per window, so "how much signal since t" is a subtraction.
        var signalPrefix: [Int32] = [0]
        /// First window of the current run of silent windows.
        var silentRunStart: Int?
        /// Where the stretch that raised the current alert began.
        var alertSince: Int?

        /// Where the open stretch began: the earlier of the alert's start and
        /// the silent run's. A stalled track that comes back with its gap
        /// filled starts a silent run later than the stall the alert saw.
        var stretchStart: Int? {
            [silentRunStart, alertSince].compactMap { $0 }.min()
        }

        func signalWindows(from start: Int, to end: Int) -> Int {
            let a = min(max(0, start), windows)
            let b = min(max(0, end), windows)
            return b > a ? Int(signalPrefix[b] - signalPrefix[a]) : 0
        }
    }

    public let alertSeconds: Double
    private let alertWindows: Int
    private let stallWindows: Int
    private var states: [CaptureTrack: TrackState]
    private var stretches: [Stretch] = []

    /// `tracks` are the ones being watched. A track left out (or dropped with
    /// `stopWatching`) is neither alerted about nor counted as the other side.
    public init(
        tracks: Set<CaptureTrack> = Set(CaptureTrack.allCases),
        alertSeconds: Double = defaultAlertSeconds
    ) {
        self.alertSeconds = alertSeconds
        alertWindows = max(1, Int((alertSeconds / LevelMeter.windowSeconds).rounded()))
        stallWindows = Int((Self.stallSeconds / LevelMeter.windowSeconds).rounded())
        states = Dictionary(uniqueKeysWithValues: tracks.map { ($0, TrackState()) })
    }

    /// Tracks with an alert standing right now.
    public var alerting: Set<CaptureTrack> {
        Set(states.filter { $0.value.alertSince != nil }.map(\.key))
    }

    /// Stop watching a track whose levels can't be measured, so its absence
    /// isn't mistaken for silence.
    public mutating func stopWatching(_ track: CaptureTrack) {
        states[track] = nil
    }

    /// Take one completed window of `track` and return what changed.
    public mutating func ingest(_ level: WindowLevel, track: CaptureTrack) -> [Event] {
        guard var state = states[track] else { return [] }
        var events: [Event] = []
        let index = state.windows

        if level.peak < Self.silencePeak {
            if state.silentRunStart == nil { state.silentRunStart = index }
        } else {
            if let start = state.stretchStart {
                record(track, from: start, to: index, alerted: state.alertSince != nil)
            }
            if let since = state.alertSince {
                events.append(.resumed(track, silentSeconds: Self.seconds(index - since)))
            }
            state.silentRunStart = nil
            state.alertSince = nil
        }
        let signal: Int32 = level.peak >= Self.signalPeak ? 1 : 0
        state.signalPrefix.append(state.signalPrefix[index] + signal)
        state.windows = index + 1
        states[track] = state

        events += evaluate()
        return events
    }

    /// Close every open stretch at the end of the session and return all
    /// recorded stretches, in track then time order. Silences shorter than
    /// the alert time are ordinary pauses and are not kept.
    public mutating func finish() -> [Stretch] {
        let now = latest
        for track in states.keys.sorted() {
            guard var state = states[track] else { continue }
            if let start = state.stretchStart {
                record(track, from: start, to: now, alerted: state.alertSince != nil)
            } else if now - state.windows > stallWindows {
                record(track, from: state.windows, to: now, alerted: false)
            }
            state.silentRunStart = nil
            state.alertSince = nil
            states[track] = state
        }
        return stretches.sorted {
            ($0.track, $0.startSeconds) < ($1.track, $1.startSeconds)
        }
    }

    // MARK: -

    /// The furthest any watched track has got: "now" on the session timeline.
    private var latest: Int { states.values.map(\.windows).max() ?? 0 }

    private mutating func evaluate() -> [Event] {
        let now = latest
        var events: [Event] = []
        for track in states.keys.sorted() {
            guard var state = states[track], state.alertSince == nil else { continue }
            let since: Int
            if let start = state.silentRunStart {
                since = start
            } else if now - state.windows > stallWindows {
                since = state.windows
            } else {
                continue
            }
            guard now - since >= alertWindows else { continue }

            // Signal in the last alertWindows of any other track, not over the
            // whole stretch: a track dead from the start of a meeting that
            // only got going later must still alert once it does.
            let needed = Int((Double(alertWindows) * Self.otherSignalFraction).rounded(.up))
            let otherHasSignal = states.contains { entry in
                entry.key != track
                    && entry.value.signalWindows(
                        from: entry.value.windows - alertWindows,
                        to: entry.value.windows
                    ) >= needed
            }
            guard otherHasSignal else { continue }

            state.alertSince = since
            states[track] = state
            events.append(.silent(track, sinceSeconds: Self.seconds(since)))
        }
        return events
    }

    private mutating func record(_ track: CaptureTrack, from start: Int, to end: Int, alerted: Bool) {
        guard end > start, alerted || end - start >= alertWindows else { return }
        stretches.append(Stretch(
            track: track,
            startSeconds: Self.seconds(start),
            endSeconds: Self.seconds(end),
            alerted: alerted
        ))
    }

    /// Window index to seconds, to the window's own precision.
    static func seconds(_ windows: Int) -> Double {
        (Double(windows) * LevelMeter.windowSeconds * 10).rounded() / 10
    }

    /// The `silent_stretches` value for meta.json: every track key present,
    /// each with its stretches (often none). Milliseconds as integers, like
    /// `start_offset_ms`, because JSONSerialization writes a Double such as
    /// 16.3 as 16.300000000000001.
    public static func metaValue(_ stretches: [Stretch]) -> [String: [[String: Any]]] {
        var result: [String: [[String: Any]]] = [:]
        for track in CaptureTrack.allCases { result[track.rawValue] = [] }
        for s in stretches {
            result[s.track.rawValue, default: []].append([
                "start_ms": Int((s.startSeconds * 1000).rounded()),
                "end_ms": Int((s.endSeconds * 1000).rounded()),
                "alerted": s.alerted,
            ])
        }
        return result
    }
}
