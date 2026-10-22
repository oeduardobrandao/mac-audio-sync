import Foundation

/// Streaming 16-bit PCM stereo little-endian WAV writer. Sizes in the header are patched in
/// `finish()`. Not thread-safe: use from one thread at a time.
///
/// RIFF sizes are 32-bit, so a file holds at most `maxFrames` frames (~6.2 h at 48 kHz). `append`
/// writes up to that limit and then throws; the file stays valid once `finish()` runs.
final class WavWriter {
    static let headerBytes = 44
    static let bytesPerFrame = 4
    /// Largest frame count whose RIFF size (data bytes + 36) still fits in a UInt32.
    static let maxFrames = (Int64(UInt32.max) - Int64(headerBytes - 8)) / Int64(bytesPerFrame)

    let url: URL
    let sampleRate: Int
    /// Frame capacity of this file (`WavWriter.maxFrames` unless lowered for tests).
    let maxFrames: Int64
    private(set) var framesWritten: Int64 = 0

    private let handle: FileHandle
    private var buffer: [UInt8] = []
    private var finished = false
    private static let flushThreshold = 64 * 1024

    init(url: URL, sampleRate: Int, maxFrames: Int64 = WavWriter.maxFrames) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.maxFrames = min(max(maxFrames, 0), Self.maxFrames)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw OutputEngineError.wavFile("cannot create \(url.path)")
        }
        handle = try FileHandle(forWritingTo: url)
        buffer.reserveCapacity(Self.flushThreshold + 4 * 4096)
        appendHeader(dataBytes: 0)
        try flush()
    }

    deinit { try? finish() }

    /// Appends planar Float32 frames, clipped to [-1, 1]. Frames beyond `maxFrames` are dropped and
    /// the call throws (after writing the frames that still fit).
    func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int) throws {
        precondition(!finished, "WavWriter used after finish()")
        let accepted = Int(min(Int64(max(frames, 0)), maxFrames - framesWritten))
        for i in 0..<accepted {
            appendSample(left[i])
            appendSample(right[i])
        }
        framesWritten += Int64(accepted)
        if buffer.count >= Self.flushThreshold { try flush() }
        if accepted < frames {
            throw OutputEngineError.wavFile("\(url.lastPathComponent) reached the WAV size limit of \(maxFrames) frames;"
                                            + " recording stopped")
        }
    }

    /// Flushes, patches the RIFF and data sizes and closes the file. Idempotent.
    func finish() throws {
        guard !finished else { return }
        finished = true
        defer { try? handle.close() }
        try flush()
        // framesWritten <= maxFrames, so both sizes fit and stay frame-aligned.
        let dataBytes = UInt32(framesWritten * Int64(Self.bytesPerFrame))
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: Self.littleEndianBytes(dataBytes + UInt32(Self.headerBytes - 8)))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: Self.littleEndianBytes(dataBytes))
    }

    private func flush() throws {
        guard !buffer.isEmpty else { return }
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    private func appendSample(_ value: Float) {
        let clipped = value.isNaN ? 0 : Swift.max(-1, Swift.min(1, value))
        let sample = UInt16(bitPattern: Int16((clipped * 32767).rounded()))
        buffer.append(UInt8(truncatingIfNeeded: sample))
        buffer.append(UInt8(truncatingIfNeeded: sample >> 8))
    }

    private func appendHeader(dataBytes: UInt32) {
        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let blockAlign = channels * bitsPerSample / 8
        buffer += Array("RIFF".utf8)
        buffer += Self.littleEndianBytes(dataBytes &+ 36)
        buffer += Array("WAVEfmt ".utf8)
        buffer += Self.littleEndianBytes(UInt32(16))            // fmt chunk size
        buffer += Self.littleEndianBytes(UInt16(1))             // PCM
        buffer += Self.littleEndianBytes(channels)
        buffer += Self.littleEndianBytes(UInt32(sampleRate))
        buffer += Self.littleEndianBytes(UInt32(sampleRate) * UInt32(blockAlign))
        buffer += Self.littleEndianBytes(blockAlign)
        buffer += Self.littleEndianBytes(bitsPerSample)
        buffer += Array("data".utf8)
        buffer += Self.littleEndianBytes(dataBytes)
    }

    private static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
