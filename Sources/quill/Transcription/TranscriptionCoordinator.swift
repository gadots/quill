import Foundation
import QuillCore

/// Post-recording pipeline: a serial queue of session folders to transcribe.
/// mic.caf → "me", system.caf → "them"; each track's segments are shifted by
/// its start offset, merged by timestamp, and written as transcript.json
/// (canonical) plus transcript.md (readable). The filesystem is the queue —
/// `resumePending()` rescans at launch, so a crash or quit mid-transcription
/// just retries on next run. Failures append to the session's transcribe.log
/// and never block later jobs.
actor TranscriptionCoordinator {
    enum Status: Sendable {
        case idle
        case transcribing(session: String, queued: Int)
        case failed(session: String)
    }

    private var queue: [URL] = []
    /// Queued plus currently transcribing. `queue` alone isn't enough: the
    /// session being worked on has already been removed from it, so a second
    /// scan would hand it out again.
    private var claimed: Set<URL> = []
    /// The session being recorded right now, if any. It has a meta.json and
    /// audio but no transcript, so it matches every "pending" test — and its
    /// tracks are still open for writing.
    private var activeSession: URL?
    private var draining = false
    private var engine: TranscriptionEngine?
    private var lastFailure: String?
    private var statusHandler: (@Sendable (Status) -> Void)?

    func setStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) {
        statusHandler = handler
    }

    /// Tell the coordinator which session is live, so a scan never picks up a
    /// file that is still being written. Pass nil when recording stops.
    func setActiveSession(_ dir: URL?) {
        activeSession = dir
    }

    /// Queue a finished session. With transcription disabled in config, the
    /// on_stop hook still fires — it just gets an untranscribed folder.
    func enqueue(_ sessionDir: URL) {
        guard Config.transcriptionEnabled() else {
            compactTracks(in: sessionDir)
            runHook(for: sessionDir)
            return
        }
        claim(sessionDir)
        drainIfIdle()
    }

    /// Scan the recordings root for sessions that hold audio but no
    /// transcript. Folder names sort chronologically, so oldest-first is a
    /// name sort.
    ///
    /// A session is a candidate on the strength of its audio, not its
    /// bookkeeping: a crash mid-meeting leaves PCM-in-CAF behind that
    /// `CAFRepair` makes readable again, and it should be transcribed on the
    /// next launch even if meta.json is missing or truncated.
    func resumePending(root: URL) {
        guard Config.transcriptionEnabled() else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return }

        let fm = FileManager.default
        let pending = entries
            .filter { dir in
                guard !fm.fileExists(
                    atPath: dir.appendingPathComponent("transcript.json").path
                ) else { return false }
                return fm.fileExists(atPath: dir.appendingPathComponent("meta.json").path)
                    || SessionMeta.knownTracks.contains {
                        fm.fileExists(atPath: dir.appendingPathComponent($0.file).path)
                    }
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var resumed = 0
        for dir in pending where dir != activeSession {
            if claim(dir) { resumed += 1 }
        }
        if resumed > 0 {
            FileHandle.standardError.write(Data(
                "resuming \(resumed) untranscribed session(s)\n".utf8
            ))
        }
        drainIfIdle()
    }

    // MARK: -

    /// Add a session to the queue unless it is already queued or in
    /// progress. Returns whether it was newly claimed.
    @discardableResult
    private func claim(_ dir: URL) -> Bool {
        guard claimed.insert(dir).inserted else { return false }
        queue.append(dir)
        return true
    }

    private func drainIfIdle() {
        guard !draining, !queue.isEmpty else { return }
        draining = true
        lastFailure = nil
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            defer { claimed.remove(dir) }
            publish(.transcribing(session: dir.lastPathComponent, queued: queue.count))
            do {
                try await transcribe(dir)
                notifyUser(title: "quill — transcript ready", body: dir.lastPathComponent)
                // After the notification, so the transcript isn't held up;
                // before the hook, so it sees the files as they will stay.
                compactTracks(in: dir)
                runHook(for: dir)
            } catch {
                log(dir, "transcription failed: \(error)")
                lastFailure = dir.lastPathComponent
                notifyUser(
                    title: "quill — transcription failed",
                    body: "\(dir.lastPathComponent) — see transcribe.log"
                )
            }
        }
        await engine?.release()
        engine = nil
        publish(lastFailure.map { .failed(session: $0) } ?? .idle)
        draining = false
        // An enqueue that landed between the loop exiting and the release
        // finishing would otherwise sit until the next enqueue.
        drainIfIdle()
    }

    private func transcribe(_ dir: URL) async throws {
        let meta = try readMeta(dir)
        // A track restarted after a device change (#8) has several files; the
        // merge below keeps each on its own offset, so the gap stays a gap.
        for (track, status) in meta.trackStatus.sorted(by: { $0.key < $1.key }) where status != .complete {
            let files = meta.tracks.filter { $0.speaker == track.speaker }.map(\.file)
            log(dir, "\(track.rawValue) track \(status.rawValue): \(files.joined(separator: ", "))")
        }
        if meta.status == .recording {
            log(dir, "recovering an interrupted session — transcribing what was written")
            // The recorders never closed these files. PCM tracks only need
            // their data size set to what reached disk (#39).
            // Every segment on disk, including one started too shortly before
            // the crash to be listed in meta.json (#8).
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            var files = meta.tracks.map(\.file)
            for file in SessionMeta.recovered(files: names).tracks.map(\.file) where !files.contains(file) {
                files.append(file)
            }
            for file in files {
                let audio = dir.appendingPathComponent(file)
                guard FileManager.default.fileExists(atPath: audio.path) else { continue }
                if let line = CAFRepair.repair(fileAt: audio).logLine {
                    log(dir, "\(file): \(line)")
                }
            }
        }
        let engine = try await preparedEngine()

        var merged: [Transcript.Segment] = []
        for track in meta.tracks {
            let audio = dir.appendingPathComponent(track.file)
            guard FileManager.default.fileExists(atPath: audio.path) else {
                log(dir, "skipping missing track \(track.file)")
                continue
            }
            // 16 kHz mono with every channel mixed in, converted a chunk at a
            // time (#7). If that fails the track still goes to the engine as
            // recorded: a transcript of one channel beats none.
            var input = audio
            var prepared: AudioPreprocessor.Prepared?
            do {
                let ready = try AudioPreprocessor.prepare(audio)
                prepared = ready
                input = ready.url
                log(dir, "\(track.file): \(ready.logLine)")
            } catch AudioPreprocessor.PreprocessError.empty {
                // The engine reports an empty track below, as it always has.
            } catch {
                log(dir, "\(track.file): preprocessing failed (\(error)) — transcribing it as recorded")
            }
            defer { if let prepared { try? FileManager.default.removeItem(at: prepared.url) } }

            log(dir, "transcribing \(track.file) (\(engine.name), \(engine.model))")
            // One bad track (empty, truncated) shouldn't cost us the other's
            // transcript — log it and keep going.
            let segments: [TranscriptSegment]
            do {
                segments = try await engine.transcribe(input)
            } catch {
                log(dir, "skipping \(track.file): \(error)")
                continue
            }
            let alignment = track.alignment
            merged += segments.map {
                Transcript.Segment(
                    speaker: track.speaker,
                    start_ms: alignment.sessionMilliseconds($0.start),
                    end_ms: alignment.sessionMilliseconds($0.end),
                    text: $0.text
                )
            }
        }
        merged.sort { $0.start_ms < $1.start_ms }

        let transcript = Transcript(
            engine: engine.name,
            model: engine.model,
            created_at: ISO8601DateFormatter().string(from: Date()),
            segments: merged
        )
        try transcript.write(to: dir)
        log(dir, "done — \(merged.count) segments")
    }

    /// meta.json, or — when it is missing or unparseable because the session
    /// was cut short — whatever tracks are actually on disk.
    private func readMeta(_ dir: URL) throws -> SessionMeta {
        if let meta = try? SessionMeta.read(from: dir), !meta.tracks.isEmpty {
            return meta
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let recovered = SessionMeta.recovered(files: names)
        guard !recovered.tracks.isEmpty else { throw SessionMeta.MetaError.unreadable(dir) }
        log(dir, "meta.json missing or unreadable — recovered \(recovered.tracks.count) track(s)")
        return recovered
    }

    /// Shrink a finished session's PCM tracks to AAC (see `TrackFile`). Runs
    /// once the transcript is written, or straight away when transcription is
    /// off; a track that fails to compact stays PCM, which is only bigger.
    private func compactTracks(in dir: URL) {
        // Every segment file in the folder (#8), whatever meta.json lists.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for file in SessionMeta.recovered(files: names).tracks.map(\.file) {
            let audio = dir.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: audio.path) else { continue }
            if let line = TrackFile.compact(audio).logLine {
                log(dir, "\(file): \(line)")
            }
        }
    }

    private func preparedEngine() async throws -> TranscriptionEngine {
        // Read on every job, not once per drain: a model switched in config
        // while a backlog drains applies from the next session on, rather
        // than after a restart.
        let model = try Config.transcriptionModel()
        if let current = self.engine, current.model == model.identifier { return current }
        await self.engine?.release()
        self.engine = nil

        let configured = Config.transcriptionEngine()
        if configured != "parakeet" {
            FileHandle.standardError.write(Data(
                "warning: unknown transcription engine \"\(configured)\" — using parakeet\n".utf8
            ))
        }
        let fresh = ParakeetEngine(model: model)
        try await fresh.prepare()
        self.engine = fresh
        return fresh
    }

    /// Fires the configured on_stop shell command with the session directory
    /// as its sole argument, after the transcript exists (or immediately after
    /// recording when transcription is disabled).
    private func runHook(for dir: URL) {
        guard let cmd = Config.onStop() else { return }
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", "\(cmd) \"$0\"", dir.path]
        do {
            try task.run()
        } catch {
            log(dir, "on_stop hook failed to launch: \(error)")
        }
    }

    private func log(_ dir: URL, _ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        let url = dir.appendingPathComponent("transcribe.log")
        if let handle = FileHandle(forWritingAtPath: url.path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    private func publish(_ status: Status) {
        statusHandler?(status)
    }
}
