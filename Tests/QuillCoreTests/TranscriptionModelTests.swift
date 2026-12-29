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
        #expect(try c.transcription?.resolvedModel() == expected)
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
