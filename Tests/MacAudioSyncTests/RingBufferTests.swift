import XCTest
import AudioToolbox
import SyncCore

/// Deterministic xorshift64 generator for reproducible test data.
private struct RingTestRNG {
    var state: UInt64

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func int16() -> Int16 { Int16(truncatingIfNeeded: next()) }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

final class RingBufferTests: XCTestCase {
    private func makeRing(_ log2: UInt32) -> OpaquePointer {
        guard let ring = sc_ring_create(log2) else { fatalError("ring allocation failed") }
        return ring
    }

    private func writeF32(_ ring: OpaquePointer, _ start: Int64, _ samples: [Float]) -> UInt32 {
        samples.withUnsafeBufferPointer { sc_ring_write_f32(ring, start, $0.baseAddress, UInt32(samples.count / 2)) }
    }

    private func readF32(_ ring: OpaquePointer, _ start: Int64, _ frames: Int) -> [Float]? {
        var out = [Float](repeating: .nan, count: frames * 2)
        let got = out.withUnsafeMutableBufferPointer { sc_ring_read_f32(ring, start, $0.baseAddress, UInt32(frames)) }
        return got == UInt32(frames) ? out : nil
    }

    /// Interleaved stereo frames where frame f = (f, -f) / 2^20 (exactly representable).
    private func ramp(_ start: Int64, _ frames: Int) -> [Float] {
        (0..<frames).flatMap { i -> [Float] in
            let v = Float(start + Int64(i)) / 1_048_576
            return [v, -v]
        }
    }

    func testEmptyRing() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        XCTAssertEqual(sc_ring_capacity(ring), 1024)
        XCTAssertEqual(sc_ring_written_end(ring), Int64.min)
        XCTAssertEqual(sc_ring_first_frame(ring), Int64.min)
        XCTAssertNil(readF32(ring, 0, 1))
        XCTAssertNil(sc_ring_create(0))
        XCTAssertNil(sc_ring_create(40))
    }

    func testInt16RoundTripIsBitExactAcrossWrapAround() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        var rng = RingTestRNG(state: 0x9E37_79B9_7F4A_7C15)
        let start: Int64 = 5_000
        var source: [Int16] = []
        var frame = start
        while source.count < 2 * 3_000 {
            let n = 1 + rng.below(300)
            var chunk = (0..<(2 * n)).map { _ in rng.int16() }
            if source.isEmpty { chunk[0] = .min; chunk[1] = .max; chunk[2] = -1; chunk[3] = 0 }
            let appended = chunk.withUnsafeBufferPointer { sc_ring_write_i16(ring, frame, $0.baseAddress, UInt32(n)) }
            XCTAssertEqual(appended, UInt32(n))
            var back = [Int16](repeating: 0, count: 2 * n)
            let got = back.withUnsafeMutableBufferPointer { sc_ring_read_i16(ring, frame, $0.baseAddress, UInt32(n)) }
            XCTAssertEqual(got, UInt32(n))
            XCTAssertEqual(back, chunk)
            source += chunk
            frame += Int64(n)
        }
        XCTAssertEqual(sc_ring_written_end(ring), frame)
        XCTAssertEqual(sc_ring_first_frame(ring), start)

        // The newest full capacity spans the physical wrap point.
        var tail = [Int16](repeating: 0, count: 2 * 1024)
        let got = tail.withUnsafeMutableBufferPointer { sc_ring_read_i16(ring, frame - 1024, $0.baseAddress, 1024) }
        XCTAssertEqual(got, 1024)
        XCTAssertEqual(tail, Array(source.suffix(2 * 1024)))
    }

    func testFloatToInt16RoundsAndClips() {
        let ring = makeRing(4)
        defer { sc_ring_destroy(ring) }
        let input: [Float] = [1.5, -1.5, 0.5, -0.5, 1.0 / 65_536, -3.0 / 65_536]
        XCTAssertEqual(writeF32(ring, 0, input), 3)
        var out = [Int16](repeating: 0, count: 6)
        let got = out.withUnsafeMutableBufferPointer { sc_ring_read_i16(ring, 0, $0.baseAddress, 3) }
        XCTAssertEqual(got, 3)
        XCTAssertEqual(out, [32_767, -32_768, 16_384, -16_384, 0, -2])  // lrintf: ties to even
    }

    func testNegativeStartFramesAreRejected() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        // On an empty ring: INT64_MIN is the "empty" sentinel and must never become firstFrame.
        XCTAssertEqual(writeF32(ring, Int64.min, ramp(0, 10)), 0)
        XCTAssertEqual(writeF32(ring, -1, ramp(0, 10)), 0)
        XCTAssertEqual(sc_ring_written_end(ring), Int64.min)

        XCTAssertEqual(writeF32(ring, 1_000, ramp(1_000, 1_000)), 1_000)
        // writtenEnd - startFrame would overflow int64 here.
        XCTAssertEqual(writeF32(ring, Int64.min + 1_000, ramp(0, 10)), 0)
        XCTAssertEqual(writeF32(ring, -5, ramp(0, 10)), 0)
        XCTAssertEqual(sc_ring_written_end(ring), 2_000)
        XCTAssertEqual(sc_ring_first_frame(ring), 1_000)
        XCTAssertEqual(readF32(ring, 1_500, 500), ramp(1_500, 500))
        XCTAssertEqual(writeF32(ring, 2_000, ramp(2_000, 10)), 10, "still writable")
    }

    func testOverlappingPrefixIsSkipped() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        XCTAssertEqual(writeF32(ring, 0, [Float](repeating: 1, count: 200)), 100)
        XCTAssertEqual(writeF32(ring, 50, [Float](repeating: 2, count: 200)), 50)
        XCTAssertEqual(sc_ring_written_end(ring), 150)
        XCTAssertEqual(sc_ring_first_frame(ring), 0)
        let all = readF32(ring, 0, 150)
        XCTAssertEqual(all.map { Array($0[0..<200]) }, [Float](repeating: 1, count: 200))
        XCTAssertEqual(all.map { Array($0[200..<300]) }, [Float](repeating: 2, count: 100))
        // Entirely duplicate data appends nothing.
        XCTAssertEqual(writeF32(ring, 10, [Float](repeating: 3, count: 40)), 0)
        XCTAssertEqual(sc_ring_written_end(ring), 150)
    }

    func testGapRestartsTheRun() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        XCTAssertEqual(writeF32(ring, 0, ramp(0, 100)), 100)
        XCTAssertEqual(writeF32(ring, 200, ramp(200, 50)), 50)
        XCTAssertEqual(sc_ring_first_frame(ring), 200)
        XCTAssertEqual(sc_ring_written_end(ring), 250)
        XCTAssertNil(readF32(ring, 50, 10), "frames of the previous run are no longer valid")
        XCTAssertNil(readF32(ring, 150, 60), "the gap itself is not valid")
        XCTAssertEqual(readF32(ring, 200, 50), ramp(200, 50))
    }

    func testReadsOutsideTheValidRangeFail() {
        let ring = makeRing(8)
        defer { sc_ring_destroy(ring) }
        var frame: Int64 = 0
        while frame < 1_000 {
            XCTAssertEqual(writeF32(ring, frame, ramp(frame, 100)), 100)
            frame += 100
        }
        XCTAssertNil(readF32(ring, 0, 10), "overwritten")
        XCTAssertNil(readF32(ring, 1_000 - 257, 10), "one frame overwritten")
        XCTAssertEqual(readF32(ring, 1_000 - 256, 256), ramp(1_000 - 256, 256))
        XCTAssertNil(readF32(ring, 990, 11), "not written yet")
        XCTAssertNil(readF32(ring, 1_000, 1))
        XCTAssertEqual(readF32(ring, 999, 1), ramp(999, 1))
    }

    func testOversizedWriteKeepsTheNewestCapacity() {
        let ring = makeRing(6)
        defer { sc_ring_destroy(ring) }
        XCTAssertEqual(writeF32(ring, 10, ramp(10, 200)), 200)
        XCTAssertEqual(sc_ring_written_end(ring), 210)
        XCTAssertEqual(readF32(ring, 210 - 64, 64), ramp(210 - 64, 64))
        XCTAssertNil(readF32(ring, 210 - 65, 1))
    }

    // MARK: - AudioBufferList writes

    private func withABL(_ buffers: [[Float]], channelsPerBuffer: UInt32,
                         _ body: (UnsafePointer<AudioBufferList>) -> Void) {
        let abl = AudioBufferList.allocate(maximumBuffers: buffers.count)
        var storage: [UnsafeMutablePointer<Float>] = []
        defer {
            storage.forEach { $0.deallocate() }
            free(abl.unsafeMutablePointer)
        }
        for (i, samples) in buffers.enumerated() {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
            p.initialize(from: samples, count: samples.count)
            storage.append(p)
            abl[i] = AudioBuffer(mNumberChannels: channelsPerBuffer,
                                 mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
                                 mData: UnsafeMutableRawPointer(p))
        }
        body(UnsafePointer(abl.unsafeMutablePointer))
    }

    func testWriteABLInterleavedStereo() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        withABL([ramp(0, 64)], channelsPerBuffer: 2) { abl in
            XCTAssertEqual(sc_ring_write_abl(ring, 0, abl, 64), 64)
        }
        XCTAssertEqual(readF32(ring, 0, 64), ramp(0, 64))
    }

    func testWriteABLPlanar() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        let left = (0..<64).map { Float($0) / 128 }
        let right = (0..<64).map { -Float($0) / 64 }
        withABL([left, right], channelsPerBuffer: 1) { abl in
            // The frame count is bounded by the buffers' byte size.
            XCTAssertEqual(sc_ring_write_abl(ring, 100, abl, 1_000), 64)
        }
        let back = readF32(ring, 100, 64) ?? []
        XCTAssertEqual(stride(from: 0, to: back.count, by: 2).map { back[$0] }, left)
        XCTAssertEqual(stride(from: 1, to: back.count, by: 2).map { back[$0] }, right)
    }

    func testWriteABLMonoIsDuplicated() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        let mono = (0..<32).map { Float($0) / 32 }
        withABL([mono], channelsPerBuffer: 1) { abl in
            XCTAssertEqual(sc_ring_write_abl(ring, 0, abl, 32), 32)
        }
        XCTAssertEqual(readF32(ring, 0, 32), mono.flatMap { [$0, $0] })
    }

    func testWriteABLFourChannelsKeepsFirstTwo() {
        let ring = makeRing(10)
        defer { sc_ring_destroy(ring) }
        let quad = (0..<16).flatMap { f -> [Float] in [Float(f), -Float(f), 99, -99] }
        withABL([quad], channelsPerBuffer: 4) { abl in
            XCTAssertEqual(sc_ring_write_abl(ring, 0, abl, 100), 16)
        }
        XCTAssertEqual(readF32(ring, 0, 16), (0..<16).flatMap { f -> [Float] in [Float(f), -Float(f)] })
    }
}
