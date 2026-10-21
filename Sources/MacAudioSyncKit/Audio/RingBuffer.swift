import Foundation
import SyncCore

/// Swift owner of an `sc_ring`. Thread-safety follows SyncCore: one writer thread, any readers.
public final class RingBuffer {
    public let raw: OpaquePointer

    public init(capacityLog2: UInt32 = AppConstants.ringCapacityLog2) {
        guard let r = sc_ring_create(capacityLog2) else { fatalError("ring allocation failed") }
        raw = r
    }

    deinit { sc_ring_destroy(raw) }

    public var capacity: Int64 { sc_ring_capacity(raw) }

    /// Exclusive end of written frames, nil when empty.
    public var writtenEnd: Int64? {
        let v = sc_ring_written_end(raw)
        return v == Int64.min ? nil : v
    }

    /// First valid frame of the current contiguous run, nil when empty.
    public var firstFrame: Int64? {
        let v = sc_ring_first_frame(raw)
        return v == Int64.min ? nil : v
    }

    /// Append Int16 interleaved stereo (little-endian) frames. Returns frames appended.
    @discardableResult
    public func write(startFrame: Int64, int16Interleaved data: Data) -> Int {
        let frames = data.count / 4
        guard frames > 0 else { return 0 }
        return data.withUnsafeBytes { buf in
            Int(sc_ring_write_i16(raw, startFrame, buf.bindMemory(to: Int16.self).baseAddress, UInt32(frames)))
        }
    }

    /// Append Float32 interleaved stereo frames. Returns frames appended.
    @discardableResult
    public func write(startFrame: Int64, floatInterleaved: UnsafePointer<Float>, frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        return Int(sc_ring_write_f32(raw, startFrame, floatInterleaved, UInt32(frames)))
    }

    /// Copy frames out as Int16 interleaved little-endian; nil if not fully available.
    public func readInt16(startFrame: Int64, frames: Int) -> Data? {
        guard frames > 0 else { return Data() }
        var data = Data(count: frames * 4)
        let got = data.withUnsafeMutableBytes { buf in
            sc_ring_read_i16(raw, startFrame, buf.bindMemory(to: Int16.self).baseAddress, UInt32(frames))
        }
        return Int(got) == frames ? data : nil
    }
}
