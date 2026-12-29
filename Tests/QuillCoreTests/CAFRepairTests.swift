import Foundation
import Testing

@testable import QuillCore

/// Byte-level CAF fixtures: the layout Apple's writer produces (file header,
/// `desc`, a `free` pad, then `data` last), with the data size set the way a
/// crash can leave it.
@Suite("CAF repair after an interrupted write")
struct CAFRepairTests {
    private static func be64(_ v: Int64) -> [UInt8] {
        let u = UInt64(bitPattern: v)
        return (0..<8).map { UInt8(truncatingIfNeeded: u >> (56 - 8 * $0)) }
    }

    private static func be32(_ v: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) }
    }

    private static func chunk(_ type: String, size: Int64, _ body: [UInt8]) -> [UInt8] {
        Array(type.utf8) + be64(size) + body
    }

    /// 16-bit LPCM at 48 kHz, `channels` channels, `audio` bytes of samples.
    static func caf(
        format: String = "lpcm",
        channels: UInt32 = 1,
        declaredSize: Int64?,
        audio: [UInt8],
        trailer: [UInt8] = []
    ) -> [UInt8] {
        let lpcm = format == "lpcm"
        // Built step by step: one long `+` chain of array literals can exceed
        // the type checker's time limit.
        var desc: [UInt8] = be64(Int64(bitPattern: 48_000.0.bitPattern))
        desc += Array(format.utf8)
        desc += be32(2) // little-endian flag; irrelevant to repair
        desc += be32(lpcm ? 2 * channels : 0) // bytes per packet
        desc += be32(lpcm ? 1 : 1024) // frames per packet
        desc += be32(channels)
        desc += be32(lpcm ? 16 : 0)

        var data: [UInt8] = be32(0) // edit count
        data += audio

        var file: [UInt8] = Array("caff".utf8)
        file += [0, 1, 0, 0]
        file += chunk("desc", size: 32, desc)
        file += chunk("free", size: 16, [UInt8](repeating: 0, count: 16))
        file += chunk("data", size: declaredSize ?? Int64(data.count), data)
        file += trailer
        return file
    }

    /// Offset of the data chunk's size field in the layout above.
    static let sizeField: Int64 = 8 + (12 + 32) + (12 + 16) + 4
    static let audioStart = sizeField + 8 + 4

    private func plan(_ bytes: [UInt8]) -> Result<CAFRepair.Plan?, CAFRepair.PlanError> {
        let data = Data(bytes)
        return CAFRepair.plan(head: data.prefix(CAFRepair.headerReadLimit), fileLength: Int64(bytes.count)) { offset, count in
            let start = Int(offset)
            guard start < bytes.count else { return Data() }
            return Data(bytes[start..<min(bytes.count, start + count)])
        }
    }

    private let samples = [UInt8](repeating: 0x11, count: 9_600) // 4 800 mono frames, 0.1 s

    @Test("a data size of 0 (never updated before the crash) is set to every frame on disk")
    func zeroSize() throws {
        let p = try #require(try plan(Self.caf(declaredSize: 4, audio: samples)).get())
        #expect(p.sizeFieldOffset == Self.sizeField)
        #expect(p.newAudioBytes == 9_600)
        #expect(p.newChunkSize == 9_604)
        #expect(p.oldAudioBytes == 0)
        #expect(p.newFileLength == Self.audioStart + 9_600)
    }

    @Test("a stale size smaller than the audio on disk is extended")
    func staleSize() throws {
        let p = try #require(try plan(Self.caf(declaredSize: 4 + 1_000, audio: samples)).get())
        #expect(p.newAudioBytes == 9_600)
        #expect(p.oldAudioBytes == 1_000)
    }

    @Test("an unknown size (-1) is pinned to the exact length")
    func unknownSize() throws {
        let p = try #require(try plan(Self.caf(declaredSize: -1, audio: samples)).get())
        #expect(p.newAudioBytes == 9_600)
        #expect(p.oldAudioBytes == nil)
    }

    @Test("a partial frame at the end, from dying mid-write, is trimmed")
    func partialFrame() throws {
        let p = try #require(try plan(Self.caf(channels: 2, declaredSize: -1, audio: samples + [1, 2, 3])).get())
        #expect(p.bytesPerFrame == 4)
        #expect(p.newAudioBytes == 9_600)
        #expect(p.newFileLength == Self.audioStart + 9_600)
    }

    @Test("a size larger than the file (cut short) is brought down")
    func truncatedFile() throws {
        let p = try #require(try plan(Self.caf(declaredSize: 4 + 1_000_000, audio: samples)).get())
        #expect(p.newAudioBytes == 9_600)
    }

    @Test("a correctly closed file is left alone")
    func intact() throws {
        #expect(try plan(Self.caf(declaredSize: nil, audio: samples)).get() == nil)
    }

    @Test("a finished file with a chunk after the data is left alone")
    func trailingChunk() throws {
        let trailer = Array("info".utf8) + Self.be64(4) + Self.be32(0)
        #expect(try plan(Self.caf(declaredSize: nil, audio: samples, trailer: trailer)).get() == nil)
    }

    @Test("a crash before the first buffer leaves zero frames, not an error")
    func noAudio() throws {
        let p = try #require(try plan(Self.caf(declaredSize: -1, audio: [])).get())
        #expect(p.newAudioBytes == 0)
        #expect(p.newChunkSize == 4)
    }

    @Test("AAC is reported as compressed and never rewritten")
    func aac() {
        #expect(plan(Self.caf(format: "aac ", declaredSize: -1, audio: samples)) == .failure(.compressed("aac")))
    }

    @Test("a file that isn't CAF is rejected")
    func notCAF() {
        #expect(plan(Array("RIFF....WAVEfmt ".utf8)) == .failure(.notCAF))
    }

    @Test("repair rewrites the size in place and trims the partial frame on disk")
    func repairOnDisk() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("caf-repair-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(Self.caf(declaredSize: 4, audio: samples + [9])).write(to: url)

        let outcome = CAFRepair.repair(fileAt: url)
        #expect(outcome == .repaired(fromBytes: 0, toBytes: 9_600, bytesPerFrame: 2, sampleRate: 48_000))
        #expect(outcome.logLine?.contains("0.1 s of audio") == true)

        let fixed = try Data(contentsOf: url)
        #expect(Int64(fixed.count) == Self.audioStart + 9_600)
        #expect([UInt8](fixed) == Self.caf(declaredSize: nil, audio: samples))
        // Idempotent: a second pass finds nothing to do.
        #expect(CAFRepair.repair(fileAt: url) == .intact)
    }
}
