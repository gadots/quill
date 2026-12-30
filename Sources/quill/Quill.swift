import AppKit
import ArgumentParser
import Foundation
import QuillCore

@main
struct Quill: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        version: QuillVersion.current,
        subcommands: [Run.self, Doctor.self, Install.self, SelfTest.self],
        defaultSubcommand: Run.self
    )
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the menu-bar daemon (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    func run() throws {
        // ArgumentParser invokes run() on the main thread; promote that fact
        // to the type system so AppKit calls are cleanly isolated.
        try MainActor.assumeIsolated { try runMain() }
    }

    @MainActor
    private func runMain() throws {
        let root = Config.resolveRoot(cliOverride: out)

        // A failed check is never fatal here. The LaunchAgent is installed
        // with KeepAlive{SuccessfulExit: false}, so exiting non-zero made
        // launchd respawn quill every 10 seconds, forever, over something as
        // ordinary as a denied microphone — burning CPU with nothing visible
        // to the user. Start anyway and surface the problem where they will
        // actually see it. `quill doctor` still exits non-zero; it is run by a
        // human, not a supervisor.
        let checks = DoctorReport.run(recordingsRoot: root)
        if !DoctorReport.allOK(checks) {
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = AppController(root: root, checks: checks)

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            MainActor.assumeIsolated { controller.shutdown() }
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        FileHandle.standardError.write(Data(
            "quill up · recordings → \(root.path) · ^C to quit\n".utf8
        ))
        app.run()
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    func run() throws {
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    private let root: URL
    private let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private var session: RecordingSession?
    private var ticker: Timer?
    /// Redraws the level meters. Faster than the elapsed-time ticker so the
    /// meter looks live, and in the common run-loop modes so it keeps moving
    /// while the menu is open.
    private var meterTicker: Timer?
    static let meterInterval: TimeInterval = 0.2

    init(root: URL, checks: [Check] = []) {
        self.root = root
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.update(recording: false, elapsed: nil)
        menuBar.showProblems(checks.compactMap(Problem.init))

        Task { [transcription, root] in
            await transcription.setStatusHandler { status in
                Task { @MainActor [weak self] in
                    self?.showTranscription(status)
                }
            }
            await transcription.resumePending(root: root)
        }
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        stopSession()
        NSApp.terminate(nil)
    }

    private func toggle() {
        if session == nil {
            startSession()
        } else {
            stopSession()
        }
    }

    private func startSession() {
        do {
            let newSession = try RecordingSession(root: root)
            newSession.levels.onEvent = { event in
                Task { @MainActor [weak self] in self?.handleSilence(event) }
            }
            newSession.onStatus = { [weak self] status in self?.showCapture(status) }
            newSession.onDegraded = { track in
                let alert = Self.captureLostAlert(track)
                notifyUser(title: alert.title, body: alert.body)
            }
            try newSession.start()
            session = newSession
            let dir = newSession.dir
            Task { [transcription] in await transcription.setActiveSession(dir) }
            FileHandle.standardError.write(Data("● recording → \(dir.path)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
            notifyUser(title: "quill — recording failed", body: "\(error)")
            return
        }

        menuBar.update(recording: true, elapsed: "0:00")
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        let meter = Timer(timeInterval: Self.meterInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drawLevels() }
        }
        RunLoop.main.add(meter, forMode: .common)
        meterTicker = meter
    }

    private func stopSession() {
        guard let session else { return }
        session.stop()
        let elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        FileHandle.standardError.write(Data(
            "○ stopped · \(elapsed) · \(session.dir.path)\n".utf8
        ))
        self.session = nil
        ticker?.invalidate()
        ticker = nil
        meterTicker?.invalidate()
        meterTicker = nil
        menuBar.update(recording: false, elapsed: nil)

        let dir = session.dir
        Task { [transcription] in
            // Clear first: both hops land on the same actor in order, so the
            // session is no longer "live" by the time it is queued.
            await transcription.setActiveSession(nil)
            await transcription.enqueue(dir)
        }
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? "transcribing \(name) · \(queued) queued" : "transcribing \(name)"
            )
        case .failed(let name):
            menuBar.updateTranscription("transcription failed · \(name)")
        }
    }

    private func tick() {
        guard let session else { return }
        menuBar.update(
            recording: true,
            elapsed: Self.format(Date().timeIntervalSince(session.startedAt))
        )
    }

    private func drawLevels() {
        guard let session else { return }
        let peaks = session.levels.takeDisplayPeaks()
        menuBar.updateLevels(mic: peaks[.mic] ?? 0, system: peaks[.system] ?? 0)
    }

    /// A track went silent while the other has sound, or came back (#6).
    /// The menu row stays while the alert stands; the notification fires once
    /// per silent stretch, because the user may not be looking at the menu.
    /// A track whose capture is lost (#8) has its own row and notification,
    /// which say more than "silent", so its silence alert stays out of the way.
    private func handleSilence(_ event: SilenceMonitor.Event) {
        guard let session else { return }
        if case .silent(let track, _) = event, !session.status.degraded.contains(track) {
            let alert = Self.silenceAlert(track, seconds: session.levels.alertSeconds)
            notifyUser(title: alert.title, body: alert.body)
        }
        refreshSilence()
    }

    private func refreshSilence() {
        guard let session else { return }
        let standing = session.levels.alerting.subtracting(session.status.degraded)
        if let track = standing.sorted().first {
            let alert = Self.silenceAlert(track, seconds: session.levels.alertSeconds)
            menuBar.showSilence(alert.menu, settingsURL: Problem.settingsPane(for: alert.check))
        } else {
            menuBar.showSilence(nil)
        }
    }

    /// A track is being restarted after a device change, or its restarts
    /// failed (#8).
    private func showCapture(_ status: RecordingSession.CaptureStatus) {
        var lines: [String] = []
        for track in CaptureTrack.allCases {
            let name = track == .mic ? "microphone" : "system audio"
            if status.degraded.contains(track) {
                lines.append("Lost the \(name) — still trying to reconnect")
            } else if status.recovering.contains(track) {
                lines.append("Reconnecting the \(name) after a device change…")
            }
        }
        menuBar.showCapture(lines.isEmpty ? nil : lines.joined(separator: " · "))
        refreshSilence()
    }

    /// The notification for a track whose restarts all failed.
    static func captureLostAlert(_ track: CaptureTrack) -> (title: String, body: String) {
        switch track {
        case .mic:
            return (
                title: "quill — microphone lost",
                body: "The microphone stopped after a device change and couldn't be restarted. "
                    + "quill keeps trying; check the input device in Sound settings."
            )
        case .system:
            return (
                title: "quill — meeting audio lost",
                body: "System audio stopped after a device change and couldn't be restarted. "
                    + "quill keeps trying; your microphone is still recorded."
            )
        }
    }

    /// The words for a silent-track alert. `check` names the doctor check
    /// whose Settings pane usually fixes it.
    static func silenceAlert(
        _ track: CaptureTrack,
        seconds: Double
    ) -> (menu: String, title: String, body: String, check: String) {
        let duration = seconds >= 60 && seconds.truncatingRemainder(dividingBy: 60) == 0
            ? "\(Int(seconds / 60)) min"
            : "\(Int(seconds)) s"
        switch track {
        case .system:
            return (
                menu: "No system audio for \(duration) — others may not be recorded",
                title: "quill — no sound from the meeting",
                body: "System audio has been silent for \(duration) while your mic has sound. "
                    + "If others are speaking, check Screen & System Audio Recording in Privacy & Security.",
                check: "system audio"
            )
        case .mic:
            return (
                menu: "No mic audio for \(duration) — you may not be recorded",
                title: "quill — no sound from your microphone",
                body: "The microphone has been silent for \(duration) while system audio has sound. "
                    + "Check the input device and Microphone access in Privacy & Security.",
                check: "microphone"
            )
        }
    }

    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
