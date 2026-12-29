import AVFoundation
import Foundation

/// Fills a dropout with silence so a track's file stays on its device's
/// timeline (#41). Without it, every buffer the capture path missed shortens
/// the file, and everything after the hole plays early against the other
/// track.
enum Silence {
    /// Written in pieces of at most this many seconds, so a long gap never
    /// asks for one huge allocation on the capture thread.
    static let chunkSeconds: Double = 1

    static func write(frames: Int64, format: AVAudioFormat, to file: AVAudioFile) throws {
        let chunk = AVAudioFrameCount(max(1, (format.sampleRate * chunkSeconds).rounded()))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        var remaining = frames
        while remaining > 0 {
            let n = AVAudioFrameCount(min(Int64(chunk), remaining))
            buffer.frameLength = n
            // Zero every channel's bytes, interleaved or not: a fresh buffer's
            // memory isn't guaranteed to be.
            let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            for audio in list {
                if let data = audio.mData { memset(data, 0, Int(audio.mDataByteSize)) }
            }
            try file.write(from: buffer)
            remaining -= Int64(n)
        }
    }

    /// One stderr line per filled hole, so a CI log or a user's daemon log
    /// shows where a track lost audio.
    static func log(track: String, frames: Int64, rate: Double) {
        let ms = rate > 0 ? Int((Double(frames) / rate * 1000).rounded()) : 0
        FileHandle.standardError.write(Data("\(track): filled a \(ms) ms dropout (\(frames) frames) with silence\n".utf8))
    }
}
