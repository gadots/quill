import Foundation

/// The slice of meta.json the transcription pipeline needs: which files exist,
/// who they represent, and how far each track started after the earliest one.
public struct SessionMeta: Equatable {
    /// Whether the session reached a clean stop. Written at start as
    /// `.recording` and rewritten at stop, so a session interrupted by a
    /// crash, a forced quit or power loss is still identifiable as one that
    /// has audio worth transcribing.
    public enum Status: String, Sendable, Equatable {
        case recording
        case finished
    }

    public struct Track: Equatable {
        public let file: String
        public let speaker: String
        public let offsetMs: Int
        /// nominal ÷ measured sample rate for the device that captured this
        /// track. 1.0 when the session predates the measurement.
        public let rateScale: Double

        public init(file: String, speaker: String, offsetMs: Int, rateScale: Double = 1) {
            self.file = file
            self.speaker = speaker
            self.offsetMs = offsetMs
            self.rateScale = rateScale
        }

        public var alignment: TrackAlignment {
            TrackAlignment(offsetMs: offsetMs, rateScale: rateScale)
        }
    }

    /// Every piece of audio to transcribe, mic first. A track that was
    /// restarted after a device change (#8) contributes one entry per
    /// segment, each with its own offset and rate, so the merge keeps the
    /// gap between them.
    public let tracks: [Track]
    public let status: Status
    /// How each track ended (#8). Empty for sessions recorded before it.
    public let trackStatus: [CaptureTrack: TrackStatus]

    public init(tracks: [Track], status: Status = .finished, trackStatus: [CaptureTrack: TrackStatus] = [:]) {
        self.tracks = tracks
        self.status = status
        self.trackStatus = trackStatus
    }

    /// The track files a session is expected to hold, in merge order.
    public static let knownTracks: [(file: String, speaker: String)] = [
        (file: "mic.caf", speaker: "me"),
        (file: "system.caf", speaker: "them"),
    ]

    /// What a session looks like when meta.json is missing or unparseable:
    /// derived from whichever known track files are actually present. Takes a
    /// predicate rather than touching disk so the rule stays testable.
    public static func recovered(fileExists: (String) -> Bool) -> SessionMeta {
        SessionMeta(
            tracks: knownTracks
                .filter { fileExists($0.file) }
                .map { Track(file: $0.file, speaker: $0.speaker, offsetMs: 0) },
            status: .recording
        )
    }

    /// What a session looks like when meta.json is missing, from the names
    /// of the files in its folder: every track segment present, in track then
    /// segment order. Later segments' offsets are unknown without meta.json
    /// and default to 0, like every offset of a session that lost it.
    public static func recovered(files: [String]) -> SessionMeta {
        let segments = files
            .compactMap { name in CaptureTrack.segment(ofFile: name).map { (name, $0.track, $0.index) } }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
        return SessionMeta(
            tracks: segments.map { Track(file: $0.0, speaker: $0.1.speaker, offsetMs: 0) },
            status: .recording
        )
    }

    public enum MetaError: Error, CustomStringConvertible {
        case unreadable(URL)

        public var description: String {
            switch self {
            case .unreadable(let url): return "can't parse \(url.path)"
            }
        }
    }

    public static func read(from dir: URL) throws -> SessionMeta {
        let url = dir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: url) else { throw MetaError.unreadable(url) }
        return try parse(data, source: url)
    }

    /// Split out from `read` so the parsing rules can be tested against bytes
    /// rather than against a directory on disk.
    public static func parse(_ data: Data, source: URL) throws -> SessionMeta {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let files = json["files"] as? [String: String]
        else { throw MetaError.unreadable(source) }

        // Sessions recorded before offsets were captured default to 0 —
        // tracks start within tens of milliseconds of each other anyway.
        let offsets = json["start_offset_ms"] as? [String: Int] ?? [:]
        // Sessions written before `status` existed only ever got a meta.json
        // on a clean stop, so absence means finished.
        let status = (json["status"] as? String).flatMap(Status.init(rawValue:)) ?? .finished

        // Absent for sessions recorded before the clocks were measured, which
        // is exactly what a 1.0 scale means.
        let nominal = json["nominal_sample_rate"] as? [String: Double] ?? [:]
        let measured = json["measured_sample_rate"] as? [String: Double] ?? [:]
        func scale(_ key: String) -> Double {
            TrackAlignment.rateScale(nominal: nominal[key] ?? 0, measured: measured[key])
        }

        // Restarted tracks (#8) list every segment with its own offset and
        // clock. A track with no segment listed yet (meta.json as written at
        // start, or before #8) is the one file under `files`.
        let segments = json["segments"] as? [String: [[String: Any]]] ?? [:]

        var tracks: [Track] = []
        for track in CaptureTrack.allCases {
            let key = track.rawValue
            let listed = (segments[key] ?? []).compactMap { entry -> Track? in
                guard let file = entry["file"] as? String else { return nil }
                return Track(
                    file: file,
                    speaker: track.speaker,
                    offsetMs: entry["start_offset_ms"] as? Int ?? 0,
                    rateScale: TrackAlignment.rateScale(
                        nominal: entry["nominal_sample_rate"] as? Double ?? 0,
                        measured: entry["measured_sample_rate"] as? Double
                    )
                )
            }
            if !listed.isEmpty {
                tracks += listed
            } else if let file = files[key] {
                tracks.append(Track(
                    file: file, speaker: track.speaker, offsetMs: offsets[key] ?? 0, rateScale: scale(key)
                ))
            }
        }

        var trackStatus: [CaptureTrack: TrackStatus] = [:]
        for (key, value) in json["track_status"] as? [String: String] ?? [:] {
            if let track = CaptureTrack(rawValue: key), let status = TrackStatus(rawValue: value) {
                trackStatus[track] = status
            }
        }
        return SessionMeta(tracks: tracks, status: status, trackStatus: trackStatus)
    }
}
