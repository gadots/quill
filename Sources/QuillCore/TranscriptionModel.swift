import Foundation

/// The speech-to-text models quill can run, as named in config
/// (`transcription.model`). Raw values are the config schema, so renaming a
/// case breaks existing config files.
///
/// Both are Parakeet TDT 0.6B through FluidAudio; the version is a value
/// passed to the same API, not a different library. The mapping to
/// FluidAudio's own version type lives in the `quill` target, because
/// QuillCore can't import FluidAudio.
public enum TranscriptionModel: String, CaseIterable, Sendable {
    /// English only. Better on long English sessions (3.4/7.1% WER vs
    /// 5.1/8.9% for v3), so it stays available for English-only users.
    case parakeetV2 = "parakeet-v2"
    /// 25 European languages, Spanish among them (~3.45% WER on FLEURS).
    case parakeetV3 = "parakeet-v3"

    /// v3, because most of the meetings quill records are not in English and
    /// v2 turns any other language into confident English-sounding nonsense.
    /// Picking v2 is the deliberate choice, not the other way round.
    public static let `default`: TranscriptionModel = .parakeetV2 // DIAG #40 proof, not for merge

    /// The exact weights, recorded as transcript.json provenance: the Core ML
    /// repo FluidAudio downloads, so a transcript says which model wrote it.
    public var identifier: String {
        switch self {
        case .parakeetV2: return "parakeet-tdt-0.6b-v2-coreml"
        case .parakeetV3: return "parakeet-tdt-0.6b-v3-coreml"
        }
    }

    /// Short human description for `quill doctor`.
    public var languages: String {
        switch self {
        case .parakeetV2: return "English only"
        case .parakeetV3: return "multilingual, incl. Spanish and English"
        }
    }

    /// Why this model can't run on `architecture`, or nil when it can.
    ///
    /// parakeet-v2 on Intel: FluidAudio ships v2 as a Core ML neural-network
    /// model, and on x86_64 the first prediction dies in Apple's CPU padding
    /// kernel (`Espresso::general_padding_kernel_cpu`) with an integer divide
    /// by zero — SIGFPE, uncatchable, so the daemon dies and relaunches into
    /// the same pending session: a crash loop (#40). Apple Silicon runs the
    /// same kernel but arm64 integer division by zero quietly yields 0 instead
    /// of trapping, which is why it only shows up on Intel. v3 runs fine on
    /// Intel (verified on GitHub's macos-15-intel runner) and also transcribes
    /// English, so it is the answer there.
    public func unsupportedReason(on architecture: MachineArchitecture) -> String? {
        switch (self, architecture) {
        case (.parakeetV2, .intel):
            return "crashes on Intel Macs (a Core ML bug in Apple's CPU kernels, #40)"
        default:
            return nil
        }
    }

    /// This model, or the config error that says why it can't run on
    /// `architecture`.
    public func checked(on architecture: MachineArchitecture) throws -> TranscriptionModel {
        if let reason = unsupportedReason(on: architecture) {
            throw ConfigError.transcriptionModelUnsupported(self, reason: reason)
        }
        return self
    }

    /// The accepted config values, for error messages.
    public static var acceptedValues: String {
        allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
    }
}

/// The CPU family the binary is running on. Only what a model can or can't
/// run on depends on it; QuillCore stays pure Foundation, so this is decided
/// at compile time from the slice that is executing.
public enum MachineArchitecture: Sendable, Equatable {
    case appleSilicon
    case intel

    public static var current: MachineArchitecture {
        #if arch(x86_64)
        return .intel
        #else
        return .appleSilicon
        #endif
    }
}

/// A config value that parses as JSON but can't be honoured.
public enum ConfigError: Error, Equatable, CustomStringConvertible {
    case unknownTranscriptionModel(String)
    /// A known model that can't run on this Mac. Rejected like an unknown
    /// value rather than swapped for one that can: quill never downloads a
    /// ~600 MB model nobody configured.
    case transcriptionModelUnsupported(TranscriptionModel, reason: String)

    public var description: String {
        switch self {
        case .unknownTranscriptionModel(let value):
            return "transcription.model \"\(value)\" is not a known model"
                + " — use one of \(TranscriptionModel.acceptedValues)"
        case .transcriptionModelUnsupported(let model, let reason):
            return "transcription.model \"\(model.rawValue)\" \(reason)"
                + " — use \"\(TranscriptionModel.parakeetV3.rawValue)\", which also transcribes English"
        }
    }
}
