import Foundation

/// Makes a CAF track readable again after the recorder died before closing it.
///
/// Both recorders write 16-bit LPCM into CAF. LPCM is constant-size per frame,
/// so the audio bytes on disk are self-describing: the only thing a crash can
/// leave wrong is the `data` chunk's size field, which the writer may not have
/// brought up to date (readers then see zero frames, or fewer than were
/// written), plus a partial frame at the very end if the process died mid-write.
/// Repair rewrites that one size field to cover every whole frame on disk and
/// trims the partial frame. Nothing else in the file is touched.
///
/// Compressed formats (AAC) can't be fixed this way: their packets are
/// variable-size and the packet table that locates them is written only on
/// close. That is why the recorders no longer write AAC while recording (#39).
///
/// Pure Foundation so the byte-level rules are unit-tested; the recorders and
/// the transcription coordinator live in the executable target.
public enum CAFRepair {
    public enum Outcome: Equatable, Sendable {
        /// Already consistent, or not a file this repair applies to and
        /// readable as it is (a finished AAC track, say).
        case intact
        /// The data chunk's size was rewritten. Byte counts are audio bytes,
        /// without the 4-byte edit count that opens the chunk.
        case repaired(fromBytes: Int64?, toBytes: Int64, bytesPerFrame: Int, sampleRate: Double)
        /// Compressed audio (AAC): fine if it was closed, unrecoverable if it
        /// was cut off, and nothing here can tell or help. Sessions recorded
        /// before #39 are like this.
        case compressed(String)
        /// Damaged in a way this repair can't fix. The reason is for the log.
        case unrepairable(String)
    }

    /// What `plan` decided to do, without touching the file.
    public struct Plan: Equatable, Sendable {
        /// Absolute offset of the data chunk's 8-byte size field.
        public let sizeFieldOffset: Int64
        /// Value to write there: edit count plus whole frames.
        public let newChunkSize: Int64
        /// Length to truncate the file to (drops a trailing partial frame).
        public let newFileLength: Int64
        public let oldAudioBytes: Int64?
        public let newAudioBytes: Int64
        public let bytesPerFrame: Int
        public let sampleRate: Double
    }

    /// How far into the file the `data` chunk may start. Apple's writer puts
    /// `desc`, `chan`, an optional `kuki` and a `free` pad before it, all
    /// well under this.
    public static let headerReadLimit = 64 * 1024

    /// Chunk types the CAF spec defines. A declared data size that ends
    /// before the end of the file is only trusted when one of these follows
    /// it; anything else there is audio the size field never caught up with.
    static let knownChunkTypes: Set<String> = [
        "desc", "data", "pakt", "chan", "strg", "mark", "regn", "inst", "midi",
        "ovvw", "peak", "edct", "info", "uuid", "free", "kuki", "umid", "ldsc",
    ]

    /// Decide whether a CAF file needs its data size rewritten.
    /// - Parameters:
    ///   - head: the first bytes of the file, up to `headerReadLimit`.
    ///   - fileLength: the file's full length on disk.
    ///   - bytesAt: reads `count` bytes at an absolute offset. Used only to
    ///     look past a declared data end that falls inside the file, to tell a
    ///     following chunk from more audio. A closure so tests can feed bytes.
    public static func plan(
        head: Data,
        fileLength: Int64,
        bytesAt: (Int64, Int) -> Data
    ) -> Result<Plan?, PlanError> {
        let bytes = [UInt8](head)
        guard bytes.count >= 8, String(bytes: bytes[0..<4], encoding: .ascii) == "caff" else {
            return .failure(.notCAF)
        }

        var desc: (sampleRate: Double, formatID: String, bytesPerPacket: UInt32, framesPerPacket: UInt32)?
        var offset = 8
        while offset + 12 <= bytes.count {
            guard let type = String(bytes: bytes[offset..<offset + 4], encoding: .ascii) else {
                return .failure(.malformed("unreadable chunk type at \(offset)"))
            }
            let size = readInt64(bytes, at: offset + 4)
            let body = offset + 12

            if type == "desc" {
                guard size >= 32, body + 32 <= bytes.count else {
                    return .failure(.malformed("short desc chunk"))
                }
                desc = (
                    sampleRate: Double(bitPattern: UInt64(bitPattern: readInt64(bytes, at: body))),
                    formatID: String(bytes: bytes[body + 8..<body + 12], encoding: .ascii) ?? "?",
                    bytesPerPacket: readUInt32(bytes, at: body + 16),
                    framesPerPacket: readUInt32(bytes, at: body + 20)
                )
            } else if type == "data" {
                guard let desc else { return .failure(.malformed("data chunk before desc")) }
                guard desc.formatID == "lpcm" else {
                    // Four-char codes are space-padded ("aac ").
                    return .failure(.compressed(desc.formatID.trimmingCharacters(in: .whitespaces)))
                }
                guard desc.bytesPerPacket > 0, desc.framesPerPacket == 1 else {
                    return .failure(.malformed("lpcm with \(desc.bytesPerPacket) bytes per packet"))
                }
                return planData(
                    sizeFieldOffset: Int64(offset + 4),
                    declared: size,
                    audioStart: Int64(body) + 4,
                    fileLength: fileLength,
                    bytesPerFrame: Int(desc.bytesPerPacket),
                    sampleRate: desc.sampleRate,
                    bytesAt: bytesAt
                )
            }

            // Only the data chunk may carry -1 (size unknown), and it is
            // handled above; anything else negative is corruption.
            guard size >= 0, size <= Int64(Int.max - body) else {
                return .failure(.malformed("bad \(type) chunk size \(size)"))
            }
            offset = body + Int(size)
        }
        return .failure(.malformed("no data chunk in the first \(bytes.count) bytes"))
    }

    public enum PlanError: Error, Equatable, Sendable, CustomStringConvertible {
        case notCAF
        case compressed(String)
        case malformed(String)

        public var description: String {
            switch self {
            case .notCAF: return "not a CAF file"
            case .compressed(let f):
                return "\(f) audio has variable-size packets; without the packet table written on close it can't be recovered"
            case .malformed(let why): return "malformed CAF: \(why)"
            }
        }
    }

    private static func planData(
        sizeFieldOffset: Int64,
        declared: Int64,
        audioStart: Int64,
        fileLength: Int64,
        bytesPerFrame: Int,
        sampleRate: Double,
        bytesAt: (Int64, Int) -> Data
    ) -> Result<Plan?, PlanError> {
        guard fileLength >= audioStart else {
            return .failure(.malformed("file ends inside the data chunk header"))
        }
        let onDisk = fileLength - audioStart
        let wholeFrames = onDisk - onDisk % Int64(bytesPerFrame)
        // Declared size counts the 4-byte edit count; -1 means "to end of file".
        let declaredAudio: Int64? = declared >= 4 ? declared - 4 : nil

        if let declaredAudio, declaredAudio <= onDisk {
            if declaredAudio == onDisk { return .success(nil) }
            // Shorter than what is on disk. Either another chunk follows (a
            // finished file with a trailer — leave it) or the writer never
            // updated the size and the rest is audio.
            let end = audioStart + declaredAudio
            if fileLength - end >= 12,
               let type = String(data: bytesAt(end, 4), encoding: .ascii),
               knownChunkTypes.contains(type)
            {
                return .success(nil)
            }
        }
        // Everything else gets the exact size: a zero or stale size (the
        // writer never caught up), one larger than the file (cut short), and
        // -1 (unknown) too, so every reader agrees on the length and a
        // trailing partial frame is dropped.
        return .success(Plan(
            sizeFieldOffset: sizeFieldOffset,
            newChunkSize: wholeFrames + 4,
            newFileLength: audioStart + wholeFrames,
            oldAudioBytes: declaredAudio,
            newAudioBytes: wholeFrames,
            bytesPerFrame: bytesPerFrame,
            sampleRate: sampleRate
        ))
    }

    /// Inspect and, if needed, repair the file in place. Safe to call on any
    /// file: anything that isn't damaged LPCM CAF is left untouched.
    public static func repair(fileAt url: URL) -> Outcome {
        let handle: FileHandle
        do {
            handle = try FileHandle(forUpdating: url)
        } catch {
            return .unrepairable("can't open: \(error)")
        }
        defer { try? handle.close() }

        let fileLength: Int64
        let head: Data
        do {
            fileLength = try Int64(handle.seekToEnd())
            try handle.seek(toOffset: 0)
            head = try handle.read(upToCount: headerReadLimit) ?? Data()
        } catch {
            return .unrepairable("can't read: \(error)")
        }
        if fileLength == 0 { return .unrepairable("empty file") }

        let result = plan(head: head, fileLength: fileLength) { offset, count in
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return Data() }
            return (try? handle.read(upToCount: count)) ?? Data()
        }

        switch result {
        case .failure(.compressed(let format)):
            // A finished AAC file (older sessions, CI fixtures) is fine; a
            // crashed one isn't, and nothing here can help. Let the reader
            // decide.
            return .compressed(format)
        case .failure(let error):
            return .unrepairable(error.description)
        case .success(nil):
            return .intact
        case .success(let plan?):
            do {
                try handle.seek(toOffset: UInt64(plan.sizeFieldOffset))
                try handle.write(contentsOf: bigEndianBytes(plan.newChunkSize))
                if plan.newFileLength < fileLength {
                    try handle.truncate(atOffset: UInt64(plan.newFileLength))
                }
                try handle.synchronize()
            } catch {
                return .unrepairable("can't write: \(error)")
            }
            return .repaired(
                fromBytes: plan.oldAudioBytes,
                toBytes: plan.newAudioBytes,
                bytesPerFrame: plan.bytesPerFrame,
                sampleRate: plan.sampleRate
            )
        }
    }

    // MARK: - Big-endian helpers (CAF is big-endian throughout)

    static func readInt64(_ b: [UInt8], at i: Int) -> Int64 {
        var v: UInt64 = 0
        for k in 0..<8 { v = v << 8 | UInt64(b[i + k]) }
        return Int64(bitPattern: v)
    }

    static func readUInt32(_ b: [UInt8], at i: Int) -> UInt32 {
        var v: UInt32 = 0
        for k in 0..<4 { v = v << 8 | UInt32(b[i + k]) }
        return v
    }

    static func bigEndianBytes(_ value: Int64) -> Data {
        let v = UInt64(bitPattern: value)
        return Data((0..<8).map { UInt8(truncatingIfNeeded: v >> (56 - 8 * $0)) })
    }
}

extension CAFRepair.Outcome {
    /// One line for transcribe.log, or nil when there is nothing to say.
    public var logLine: String? {
        switch self {
        case .intact:
            return nil
        case let .repaired(from, to, bytesPerFrame, sampleRate):
            let seconds = sampleRate > 0 ? Double(to) / Double(bytesPerFrame) / sampleRate : 0
            let before = from.map { "\($0) bytes" } ?? "unknown size"
            return "repaired data size after interrupted write: \(before) → \(to) bytes (\(String(format: "%.1f", seconds)) s of audio)"
        case .compressed(let format):
            return "left as is: \(format) audio can't be repaired if it was cut off before close"
        case .unrepairable(let why):
            return "can't repair: \(why)"
        }
    }
}
