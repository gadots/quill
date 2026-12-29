import Foundation
import Testing

@testable import QuillCore

@Suite("transcription model")
struct TranscriptionModelTests {
    private func parse(_ json: String) -> QuillConfig {
        ConfigStore.parse(Data(json.utf8), describedBy: "test-config.json")
    }

    @Test("v3 is the default, so Spanish works without any config")
    func defaultIsV3() throws {
        #expect(TranscriptionModel.default == .parakeetV3)
        #expect(try QuillConfig.empty.transcription?.resolvedModel() == nil)
        #expect(try QuillConfig.Transcription().resolvedModel() == .parakeetV3)
        #expect(try parse(#"{"transcription": {"enabled": true}}"#)
            .transcription?.resolvedModel() == .parakeetV3)
    }

    @Test("both config values select their model", arguments: [
        ("parakeet-v2", TranscriptionModel.parakeetV2),
        ("parakeet-v3", TranscriptionModel.parakeetV3),
    ])
    func knownValues(raw: String, expected: TranscriptionModel) throws {
        let c = parse(#"{"transcription": {"model": "\#(raw)"}}"#)
        // Pinned to Apple Silicon: on Intel, v2 is refused (#40), and this
        // test is about parsing, not about where the binary runs.
        #expect(try c.transcription?.resolvedModel(on: .appleSilicon) == expected)
    }

    @Test("v2 is refused on Intel with an error that names it, the reason and the fix (#40)")
    func v2RefusedOnIntel() throws {
        let c = parse(#"{"transcription": {"model": "parakeet-v2"}}"#)
        let reason = TranscriptionModel.parakeetV2.unsupportedReason(on: .intel)
        #expect(reason != nil)
        #expect(throws: ConfigError.transcriptionModelUnsupported(.parakeetV2, reason: reason ?? "")) {
            try c.transcription?.resolvedModel(on: .intel)
        }
        let message = ConfigError.transcriptionModelUnsupported(.parakeetV2, reason: reason ?? "")
            .description
        #expect(message.contains("\"parakeet-v2\""))
        #expect(message.contains("Intel"))
        #expect(message.contains("use \"parakeet-v3\""))
        #expect(throws: ConfigError.self) { try TranscriptionModel.parakeetV2.checked(on: .intel) }
        #expect(try TranscriptionModel.parakeetV2.checked(on: .appleSilicon) == .parakeetV2)
    }

    @Test("v3 runs everywhere, and v2 still runs on Apple Silicon")
    func supportedCombinations() throws {
        #expect(TranscriptionModel.parakeetV3.unsupportedReason(on: .intel) == nil)
        #expect(TranscriptionModel.parakeetV3.unsupportedReason(on: .appleSilicon) == nil)
        #expect(TranscriptionModel.parakeetV2.unsupportedReason(on: .appleSilicon) == nil)
        let v3 = parse(#"{"transcription": {"model": "parakeet-v3"}}"#)
        #expect(try v3.transcription?.resolvedModel(on: .intel) == .parakeetV3)
    }

    @Test("the default model runs on every Mac, so a config-less Intel Mac transcribes")
    func defaultRunsEverywhere() throws {
        #expect(TranscriptionModel.default.unsupportedReason(on: .intel) == nil)
        #expect(TranscriptionModel.default.unsupportedReason(on: .appleSilicon) == nil)
        // No model key: the default goes through the same check.
        #expect(try QuillConfig.Transcription().resolvedModel(on: .intel) == .default)
    }

    @Test("the current architecture matches the slice the tests were built for")
    func currentArchitecture() {
        #if arch(x86_64)
        #expect(MachineArchitecture.current == .intel)
        #else
        #expect(MachineArchitecture.current == .appleSilicon)
        #endif
    }

    @Test("an unknown value is rejected with an error that names it and the valid ones")
    func unknownValueRejected() {
        let c = parse(#"{"transcription": {"model": "parakeet-v4"}}"#)
        #expect(throws: ConfigError.unknownTranscriptionModel("parakeet-v4")) {
            try c.transcription?.resolvedModel()
        }
        let message = ConfigError.unknownTranscriptionModel("parakeet-v4").description
        #expect(message.contains("\"parakeet-v4\""))
        #expect(message.contains("\"parakeet-v2\""))
        #expect(message.contains("\"parakeet-v3\""))
    }

    @Test("matching is exact: case and whitespace variants are rejected, not guessed")
    func exactMatch() {
        for raw in ["Parakeet-V3", " parakeet-v3", "v3", "parakeet", ""] {
            let c = parse(#"{"transcription": {"model": "\#(raw)"}}"#)
            #expect(throws: ConfigError.self) { try c.transcription?.resolvedModel() }
        }
    }

    @Test("a bad model value doesn't take the rest of the config down with it")
    func unknownValueKeepsRestOfConfig() {
        let c = parse("""
        {
          "recordings_dir": "~/Meetings",
          "transcription": {"enabled": true, "model": "whisper"}
        }
        """)
        #expect(c.recordings_dir == "~/Meetings")
        #expect(c.transcription?.enabled == true)
        #expect(c.transcription?.model == "whisper")
    }

    @Test("a non-string model is a type error, like any other wrongly typed key")
    func wrongType() {
        #expect(parse(#"{"transcription": {"model": 3}}"#) == .empty)
    }

    @Test("model is a known key, not reported as a typo")
    func modelIsKnownKey() {
        #expect(QuillConfig.Transcription.knownKeys.contains("model"))
    }

    @Test("transcript provenance names the exact Core ML weights")
    func identifiers() {
        #expect(TranscriptionModel.parakeetV2.identifier == "parakeet-tdt-0.6b-v2-coreml")
        #expect(TranscriptionModel.parakeetV3.identifier == "parakeet-tdt-0.6b-v3-coreml")
        #expect(Set(TranscriptionModel.allCases.map(\.identifier)).count
            == TranscriptionModel.allCases.count)
    }

    @Test("raw values are the config schema")
    func rawValues() {
        #expect(TranscriptionModel.allCases.map(\.rawValue) == ["parakeet-v2", "parakeet-v3"])
    }
}
