import AVFoundation
import Foundation
import QuillCore

/// Live levels for both tracks and the silent-track check (#6), fed from the
/// capture callbacks. The maths is in QuillCore (`LevelMeter`,
/// `SilenceMonitor`); this class only reads sample memory out of
/// `AVAudioPCMBuffer`s, holds the lock both callback threads share, and hands
/// events to whoever listens.
///
/// It never touches the track files: a recorder writes its buffer first and
/// shows it to the monitor after, so metering can't cost a sample on disk.
final class LevelMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var meters: [CaptureTrack: LevelMeter] = [:]
    private var monitor: SilenceMonitor
    /// Loudest window per track since the menu bar last asked.
    private var displayPeak: [CaptureTrack: Float] = [:]
    /// Tracks whose sample format can't be read; logged once, then ignored.
    private var unreadable: Set<CaptureTrack> = []
    private var handler: (@Sendable (SilenceMonitor.Event) -> Void)?

    init(alertSeconds: Double = SilenceMonitor.defaultAlertSeconds) {
        monitor = SilenceMonitor(alertSeconds: alertSeconds)
    }

    var alertSeconds: Double { monitor.alertSeconds }

    /// Called on the capture thread that produced the event. Set before start.
    var onEvent: (@Sendable (SilenceMonitor.Event) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    /// Meter a buffer the recorder has just written.
    func feed(_ track: CaptureTrack, buffer: AVAudioPCMBuffer) {
        let format = buffer.format
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        guard format.commonFormat == .pcmFormatFloat32 else {
            markUnreadable(track, format: format)
            return
        }
        let channels = Int(format.channelCount)
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        var pointers: [UnsafeBufferPointer<Float>] = []
        var stride = 1
        if format.isInterleaved {
            guard let raw = list.first?.mData,
                  Int(list[0].mDataByteSize) >= frames * channels * MemoryLayout<Float>.size
            else { return }
            let base = raw.assumingMemoryBound(to: Float.self)
            let total = frames * channels
            // Each channel's pointer starts at its first sample and steps by
            // the channel count.
            for c in 0..<channels {
                pointers.append(UnsafeBufferPointer(start: base + c, count: total - c))
            }
            stride = channels
        } else {
            for audio in list.prefix(channels) {
                guard let raw = audio.mData,
                      Int(audio.mDataByteSize) >= frames * MemoryLayout<Float>.size
                else { return }
                pointers.append(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self), count: frames))
            }
        }
        guard !pointers.isEmpty else { return }

        lock.lock()
        var current = meter(for: track, format: format)
        let windows = current.feed(channelData: pointers, frameCount: frames, stride: stride)
        meters[track] = current
        let events = ingest(windows, track: track)
        let handler = self.handler
        lock.unlock()
        deliver(events, to: handler)
    }

    /// Meter frames of silence the recorder wrote into a dropout (#41), or
    /// wrote instead of a muted buffer, so the timeline matches the file.
    func feedSilence(_ track: CaptureTrack, frames: Int64, format: AVAudioFormat) {
        guard frames > 0, format.commonFormat == .pcmFormatFloat32 else { return }
        lock.lock()
        var current = meter(for: track, format: format)
        let windows = current.feedSilence(frames: Int(frames))
        meters[track] = current
        let events = ingest(windows, track: track)
        let handler = self.handler
        lock.unlock()
        deliver(events, to: handler)
    }

    /// The loudest peak of each track since the last call, then reset. A
    /// track with no new windows reads 0 — a stalled track shows as dead.
    func takeDisplayPeaks() -> [CaptureTrack: Float] {
        lock.withLock {
            var result: [CaptureTrack: Float] = [:]
            for track in CaptureTrack.allCases { result[track] = displayPeak[track] ?? 0 }
            displayPeak = [:]
            return result
        }
    }

    /// Tracks with a silence alert standing now.
    var alerting: Set<CaptureTrack> {
        lock.withLock { monitor.alerting }
    }

    /// Close the session's stretches, for meta.json.
    func finish() -> [SilenceMonitor.Stretch] {
        lock.withLock { monitor.finish() }
    }

    // MARK: - lock held

    private func meter(for track: CaptureTrack, format: AVAudioFormat) -> LevelMeter {
        if let existing = meters[track],
           existing.sampleRate == format.sampleRate,
           existing.channels == Int(format.channelCount) {
            return existing
        }
        // First buffer, or the mic restarted raw at another shape: start a
        // fresh window. The partial window lost is under 100 ms.
        return LevelMeter(sampleRate: format.sampleRate, channels: Int(format.channelCount))
    }

    private func ingest(_ windows: [WindowLevel], track: CaptureTrack) -> [SilenceMonitor.Event] {
        var events: [SilenceMonitor.Event] = []
        for window in windows {
            displayPeak[track] = max(displayPeak[track] ?? 0, window.peak)
            events += monitor.ingest(window, track: track)
        }
        return events
    }

    private func markUnreadable(_ track: CaptureTrack, format: AVAudioFormat) {
        let first = lock.withLock { () -> Bool in
            guard !unreadable.contains(track) else { return false }
            unreadable.insert(track)
            monitor.stopWatching(track)
            return true
        }
        if first {
            FileHandle.standardError.write(Data(
                "levels: can't meter \(track.rawValue) format \(format) — silence check off for it\n".utf8
            ))
        }
    }

    private func deliver(
        _ events: [SilenceMonitor.Event],
        to handler: (@Sendable (SilenceMonitor.Event) -> Void)?
    ) {
        for event in events {
            FileHandle.standardError.write(Data((Self.describe(event) + "\n").utf8))
            handler?(event)
        }
    }

    /// One stderr line per event, so the daemon log and CI show exactly when
    /// a track went quiet and came back.
    static func describe(_ event: SilenceMonitor.Event) -> String {
        switch event {
        case .silent(let track, let since):
            return "silence alert: \(track.rawValue) track silent since \(since) s while the other track has signal"
        case .resumed(let track, let seconds):
            return "silence cleared: \(track.rawValue) track has sound again after \(seconds) s"
        }
    }
}
