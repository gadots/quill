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
    public static let `default`: TranscriptionModel = .parakeetV3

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

    /// The accepted config values, for error messages.
    public static var acceptedValues: String {
        allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
    }
}

/// A config value that parses as JSON but can't be honoured.
public enum ConfigError: Error, Equatable, CustomStringConvertible {
    case unknownTranscriptionModel(String)

    public var description: String {
        switch self {
        case .unknownTranscriptionModel(let value):
            return "transcription.model \"\(value)\" is not a known model"
                + " — use one of \(TranscriptionModel.acceptedValues)"
        }
    }
}
