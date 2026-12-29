import AVFoundation
import CoreML
import FluidAudio
import Foundation
import QuillCore

/// Parakeet TDT 0.6B via FluidAudio's Core ML port: v3 (multilingual) or v2
/// (English), per `transcription.model`. Only the configured model downloads,
/// once, into FluidAudio's managed cache (~600 MB each); after that,
/// transcription runs entirely on-device at roughly 20 seconds per hour of
/// audio on Apple Silicon.
actor ParakeetEngine: TranscriptionEngine {
    enum EngineError: Error, CustomStringConvertible {
        case notPrepared
        case unreadableAudio(URL, Error?)

        var description: String {
            switch self {
            case .notPrepared: return "parakeet engine used before prepare()"
            case .unreadableAudio(let url, let e):
                return "unreadable or empty audio \(url.lastPathComponent)"
                    + (e.map { ": \($0)" } ?? "")
            }
        }
    }

    nonisolated let name = "parakeet"
    nonisolated let model: String
    nonisolated let configured: TranscriptionModel

    private var manager: AsrManager?

    init(model: TranscriptionModel) {
        self.configured = model
        self.model = model.identifier
    }

    func prepare() async throws {
        guard manager == nil else { return }
        CrashTrace.install()
        Self.mark("prepare: downloadAndLoad \(configured.identifier)")
        #if arch(x86_64)
        let cfg = AsrModels.defaultConfiguration()
        cfg.computeUnits = .cpuOnly
        Self.mark("prepare: x86_64 -> cpuOnly")
        #else
        let cfg: MLModelConfiguration? = nil
        #endif
        let models = try await AsrModels.downloadAndLoad(configuration: cfg, version: .v2) // DIAG #40: force v2, the crashing model
        let manager = AsrManager(config: .default) // DIAG #40
        try await manager.loadModels(models)
        Self.mark("prepare: loaded")
        self.manager = manager
    }

    static func version(for model: TranscriptionModel) -> AsrModelVersion {
        switch model {
        case .parakeetV2: return .v2
        case .parakeetV3: return .v3
        }
    }

    static func asrConfig(for model: TranscriptionModel) -> ASRConfig {
        switch model {
        case .parakeetV2:
            return .default
        case .parakeetV3:
            // FluidAudio issue #594: on v3, the 80 ms of mel context it
            // prepends at each long-form chunk boundary can push the decoder
            // back to its English-biased prior, so a Spanish meeting drifts
            // into English partway through. FluidAudio's own guidance for v3
            // long-form batch transcription is to turn that context off; it
            // then starts chunks at low-energy frames instead. Meetings are
            // exactly the long-form case.
            return ASRConfig(melChunkContext: false)
        }
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard let manager else { throw EngineError.notPrepared }

        // A track with no frames (recorder died before its first buffer)
        // makes AVFoundation raise an ObjC exception deep inside the
        // resampler — uncatchable from Swift, so it takes the whole daemon
        // down. Check readability up front instead.
        do {
            let probe = try AVAudioFile(forReading: audio)
            guard probe.length > 0 else { throw EngineError.unreadableAudio(audio, nil) }
            Self.mark("transcribe: \(audio.lastPathComponent) frames=\(probe.length) format=\(probe.processingFormat)")
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        var state = try TdtDecoderState()
        Self.mark("transcribe: manager.transcribe start")
        let result = try await manager.transcribe(audio, decoderState: &state)
        Self.mark("transcribe: manager.transcribe done, \(result.text.count) chars")

        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty
                ? []
                : [TranscriptSegment(start: 0, end: result.duration, text: text)]
        }
        return SegmentGrouping.segments(
            from: words.map { TimedWord(text: $0.word, start: $0.startTime, end: $0.endTime) }
        )
    }

    // DIAGNOSTIC (#40), not for merge.
    static func mark(_ s: String) {
        FileHandle.standardError.write(Data("parakeet-diag \(Date()): \(s)\n".utf8))
    }

    func release() async {
        if let manager { await manager.cleanup() }
        manager = nil
    }
}
