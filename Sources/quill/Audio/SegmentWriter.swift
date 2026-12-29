import AVFoundation
import Foundation
import QuillCore

/// What a recorder tells the session about its track's health (#8). Events
/// speed detection up; the session's watchdog, reading `SegmentWriter`'s
/// telemetry, is what catches a track that stops without any notification.
enum RecorderEvent: Sendable {
    /// A route or configuration notification: restart only if callbacks
    /// actually stopped.
    case route(String)
    /// The current segment is wrong even if it keeps writing (the default
    /// device moved, the tap's format changed, the engine stopped): restart.
    case deviceChanged(String)
    case writeFailed(String)
}

/// The operations `RecordingSession` needs from a capture path. One
/// start/stop pair is one segment; recovery stops the recorder and starts it
/// again on the next numbered file.
protocol TrackRecorder: AnyObject {
    var track: CaptureTrack { get }
    /// Shown every buffer after it is written (#6). Set before `start`.
    var levels: LevelMonitor? { get set }
    /// Self-test only: write silence in place of every buffer.
    var muted: Bool { get set }
    /// Called on any queue. Set before `start`.
    var onEvent: (@Sendable (RecorderEvent) -> Void)? { get set }

    /// Begin a segment writing to `url`.
    func start(writingTo url: URL) throws
    /// End the current segment and describe it; nil if none was running.
    func stop() -> CaptureSegment?
    /// The current segment as it stands, for the watchdog and for meta.json
    /// while recording. Nil between segments.
    func current() -> SegmentWriter.Snapshot?
}

/// One segment's file, its clock and its telemetry, bound together for the
/// segment's lifetime. A capture callback captures this object, never the
/// recorder's mutable state, so a late callback from a torn-down engine or tap
/// can only reach its own, already closed file and can never write into the
/// next segment. (Upstream 8c46659's `SegmentFile`, extended with #41's
/// dropout padding and the host-clock stamps the alignment uses.)
final class SegmentWriter: @unchecked Sendable {
    struct Snapshot: Sendable {
        var segment: CaptureSegment
        /// Host time of the latest successful write, by the clock at the time
        /// of writing (not the buffer's stamp): what tells a stalled callback.
        var lastWriteHost: UInt64?
        var lastError: String?
    }

    let track: CaptureTrack
    let fileName: String
    /// The format buffers are written in.
    let format: AVAudioFormat

    /// The longest gap before a segment that is metered as silence. A Mac
    /// asleep overnight mid-session shouldn't hand the level monitor a day of
    /// windows.
    static let maxMeteredGapSeconds: Double = 4 * 3600

    private let fileLock = NSLock()
    private var file: AVAudioFile?

    private let stateLock = NSLock()
    private var clock: TrackClock
    private var lastWriteHost: UInt64?
    private var lastBufferEndHost: UInt64?
    private var lastError: String?
    private var gapMetered = false

    private let levels: LevelMonitor?
    private let muted: Bool
    /// End of the previous segment's audio on this track. The gap up to this
    /// segment's first buffer is shown to the level monitor as silence, so its
    /// timeline keeps up with the session's instead of lagging by every gap,
    /// which `SilenceMonitor` would read as a track stalled forever.
    private let precedingEndHost: UInt64?

    init(
        track: CaptureTrack,
        file: AVAudioFile,
        url: URL,
        format: AVAudioFormat,
        levels: LevelMonitor?,
        muted: Bool,
        precedingEndHost: UInt64?
    ) {
        self.track = track
        self.file = file
        self.fileName = url.lastPathComponent
        self.format = format
        self.levels = levels
        self.muted = muted
        self.precedingEndHost = precedingEndHost
        clock = TrackClock(nominalRate: format.sampleRate, secondsPerHostTick: HostClock.secondsPerTick)
    }

    /// Write one captured buffer in this segment's format: first the silence
    /// for any dropout before it (#41), then the buffer, then meter it.
    /// Returns the error on failure; nil on success or after `finish`, since a
    /// late callback from a closed segment is not an error.
    func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64, sampleTime: Double?) -> String? {
        let frames = Int64(buffer.frameLength)
        guard frames > 0, format.sampleRate > 0 else { return nil }

        fileLock.lock()
        guard let file else {
            fileLock.unlock()
            return nil
        }
        stateLock.lock()
        let first = clock.firstHostTime == nil
        let gap = clock.record(hostTime: hostTime, sampleTime: sampleTime, frames: frames)
        stateLock.unlock()

        var failure: String?
        do {
            if gap > 0 { try Silence.write(frames: gap, format: format, to: file) }
            if muted {
                try Silence.write(frames: frames, format: format, to: file)
            } else {
                try file.write(from: buffer)
            }
        } catch {
            failure = "\(error)"
        }
        fileLock.unlock()

        let end = hostTime &+ UInt64((Double(frames) / format.sampleRate / HostClock.secondsPerTick).rounded())
        stateLock.lock()
        if let failure {
            lastError = failure
        } else {
            lastWriteHost = HostClock.now()
            lastBufferEndHost = max(lastBufferEndHost ?? 0, end)
        }
        stateLock.unlock()
        guard failure == nil else { return failure }

        // Metering after the write: it can never cost a sample on disk.
        if first, let previous = precedingEndHost, hostTime > previous {
            let seconds = min(HostClock.seconds(from: previous, to: hostTime), Self.maxMeteredGapSeconds)
            levels?.feedSilence(track, frames: Int64(seconds * format.sampleRate), format: format)
        }
        if gap > 0 {
            Silence.log(track: track.rawValue, frames: gap, rate: format.sampleRate)
            levels?.feedSilence(track, frames: gap, format: format)
        }
        if muted {
            levels?.feedSilence(track, frames: frames, format: format)
        } else {
            levels?.feed(track, buffer: buffer)
        }
        return nil
    }

    /// The segment so far.
    func snapshot() -> Snapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return Snapshot(
            segment: CaptureSegment(
                track: track,
                file: fileName,
                firstHostTime: clock.firstHostTime,
                endHostTime: lastBufferEndHost,
                nominalRate: format.sampleRate,
                measuredRate: clock.measuredRate,
                frames: clock.framesWritten,
                dropoutFrames: clock.gapFrames,
                dropoutCount: clock.gapCount
            ),
            lastWriteHost: lastWriteHost,
            lastError: lastError
        )
    }

    /// Close the file (PCM in CAF needs no finalization pass) and return the
    /// segment. After this, no callback can touch the file.
    func finish() -> CaptureSegment {
        fileLock.lock()
        file = nil
        fileLock.unlock()
        return snapshot().segment
    }

    /// Where this segment's audio ended, for the next segment's gap.
    var endHostTime: UInt64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastBufferEndHost
    }
}
