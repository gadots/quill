import Foundation

/// One file of a track: what a recorder wrote between one start and its stop
/// (#8). A track that never restarted has exactly one, `mic.caf` or
/// `system.caf`, as every session before #8 did.
///
/// Host ticks are stored raw, as in `TrackClock`; converting them needs the
/// machine's timebase, which the caller passes in.
public struct CaptureSegment: Sendable, Equatable {
    public var track: CaptureTrack
    public var file: String
    /// Host time of the first captured buffer, and of the end of the last
    /// one. Nil when the segment never got a buffer.
    public var firstHostTime: UInt64?
    public var endHostTime: UInt64?
    public var nominalRate: Double
    public var measuredRate: Double?
    /// Frames on the file's timeline, filled dropouts included.
    public var frames: Int64
    public var dropoutFrames: Int64
    public var dropoutCount: Int

    public init(
        track: CaptureTrack,
        file: String,
        firstHostTime: UInt64? = nil,
        endHostTime: UInt64? = nil,
        nominalRate: Double = 0,
        measuredRate: Double? = nil,
        frames: Int64 = 0,
        dropoutFrames: Int64 = 0,
        dropoutCount: Int = 0
    ) {
        self.track = track
        self.file = file
        self.firstHostTime = firstHostTime
        self.endHostTime = endHostTime
        self.nominalRate = nominalRate
        self.measuredRate = measuredRate
        self.frames = frames
        self.dropoutFrames = dropoutFrames
        self.dropoutCount = dropoutCount
    }

    public var hasAudio: Bool { firstHostTime != nil && frames > 0 }
}

/// Lays a session's segments and interruptions out on one timeline for
/// meta.json. Time zero is the earliest first buffer of any segment, the same
/// zero `start_offset_ms` has always used, so every older reader keeps working
/// and a later segment's offset is simply further along it.
public enum CaptureLayout {
    /// The session's time zero: the earliest first buffer.
    public static func origin(_ segments: [CaptureSegment]) -> UInt64? {
        segments.compactMap(\.firstHostTime).min()
    }

    /// Milliseconds from `origin` to `host`, never negative.
    public static func ms(from origin: UInt64, to host: UInt64, secondsPerHostTick: Double) -> Int {
        guard host > origin else { return 0 }
        return Int((Double(host - origin) * secondsPerHostTick * 1000).rounded())
    }

    /// The meta.json fields that describe capture: `segments`, plus the keys
    /// sessions had before #8 (`files`, `start_offset_ms`,
    /// `nominal_sample_rate`, `measured_sample_rate`), filled from each
    /// track's first segment, and dropout totals across all segments.
    ///
    /// Only segments with audio are listed: one that never got a buffer has
    /// nothing to transcribe or align. A track whose every segment is empty
    /// keeps its first file under `files`, so the transcript can still say it
    /// was skipped.
    public static func metaFields(_ segments: [CaptureSegment], secondsPerHostTick: Double) -> [String: Any] {
        let zero = origin(segments)
        var files: [String: String] = [:]
        var offsets: [String: Int] = [:]
        var nominal: [String: Double] = [:]
        var measured: [String: Double] = [:]
        var listed: [String: [[String: Any]]] = [:]
        var dropoutFrames: [String: Int64] = [:]
        var dropoutCount: [String: Int] = [:]

        for track in CaptureTrack.allCases {
            let key = track.rawValue
            let own = segments.filter { $0.track == track }
            listed[key] = []
            dropoutFrames[key] = own.reduce(0) { $0 + $1.dropoutFrames }
            dropoutCount[key] = own.reduce(0) { $0 + $1.dropoutCount }
            guard let first = own.first else { continue }

            let withAudio = own.filter(\.hasAudio)
            let lead = withAudio.first ?? first
            files[key] = lead.file
            if lead.nominalRate > 0 { nominal[key] = lead.nominalRate }
            if let rate = lead.measuredRate { measured[key] = rate }
            offsets[key] = 0

            for segment in withAudio {
                guard let zero, let start = segment.firstHostTime else { continue }
                var entry: [String: Any] = [
                    "file": segment.file,
                    "start_offset_ms": ms(from: zero, to: start, secondsPerHostTick: secondsPerHostTick),
                    "frames": segment.frames,
                    "nominal_sample_rate": segment.nominalRate,
                ]
                if let end = segment.endHostTime {
                    entry["end_offset_ms"] = ms(from: zero, to: end, secondsPerHostTick: secondsPerHostTick)
                }
                if let rate = segment.measuredRate { entry["measured_sample_rate"] = rate }
                if segment.dropoutCount > 0 {
                    entry["dropout_frames"] = segment.dropoutFrames
                    entry["dropout_count"] = segment.dropoutCount
                }
                if segment == lead { offsets[key] = entry["start_offset_ms"] as? Int ?? 0 }
                listed[key, default: []].append(entry)
            }
        }

        var fields: [String: Any] = [
            "files": files,
            "start_offset_ms": offsets,
            "segments": listed,
            "dropout_frames": dropoutFrames,
            "dropout_count": dropoutCount,
        ]
        if !nominal.isEmpty { fields["nominal_sample_rate"] = nominal }
        if !measured.isEmpty { fields["measured_sample_rate"] = measured }
        return fields
    }

    /// `interruptions` for meta.json, per track, on the same timeline as the
    /// segments. The health machine counts from when recording started;
    /// `originMs` is where the first buffer fell on that clock.
    public static func interruptionsValue(
        _ byTrack: [CaptureTrack: [Interruption]],
        originMs: Int
    ) -> [String: [[String: Any]]] {
        var result: [String: [[String: Any]]] = [:]
        for track in CaptureTrack.allCases {
            result[track.rawValue] = (byTrack[track] ?? []).map { i in
                var entry: [String: Any] = [
                    "detected_ms": max(0, i.detectedMs - originMs),
                    "reason": i.reason,
                    "attempts": i.attempts,
                ]
                if let recovered = i.recoveredMs { entry["recovered_ms"] = max(0, recovered - originMs) }
                if let error = i.error { entry["error"] = error }
                return entry
            }
        }
        return result
    }
}
