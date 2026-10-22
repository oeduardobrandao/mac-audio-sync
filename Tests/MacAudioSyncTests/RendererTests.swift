import XCTest
import Foundation
import AudioToolbox
import SyncCore

private final class RenderStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// Shared state between a test and its render thread.
private final class RenderProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var renderedFrames = 0
    private var swapping = false
    private var stopping = false

    var rendered: Int {
        get { lock.withLock { renderedFrames } }
        set { lock.withLock { renderedFrames = newValue } }
    }
    var swapStarted: Bool {
        get { lock.withLock { swapping } }
        set { lock.withLock { swapping = newValue } }
    }
    var stopRequested: Bool {
        get { lock.withLock { stopping } }
        set { lock.withLock { stopping = newValue } }
    }
}

/// Offline renderer tests: sc_renderer_render is driven with synthetic output timestamps, no hardware.
final class RendererTests: XCTestCase {
    /// Arbitrary local-clock origin of the simulated output stream.
    private static let t0: Int64 = 1_000_000_000_000

    /// Owns a renderer + ring and simulates a device that consumes `blockSize` frames per callback.
    private final class Harness {
        let renderer: OpaquePointer
        let ring: OpaquePointer
        let outRate: Double
        /// True device rate deviation from nominal (simulates the DAC clock vs. the local clock).
        var deviceSkew = 0.0
        /// Output frames rendered so far.
        private(set) var outFrame: Int64 = 0

        init(outRate: Double = 44_100, streamRate: Double = 44_100, ringLog2: UInt32 = 21, maxFrames: UInt32 = 4_096) {
            self.outRate = outRate
            guard let r = sc_renderer_create(outRate, streamRate, maxFrames), let g = sc_ring_create(ringLog2) else {
                fatalError("allocation failed")
            }
            renderer = r
            ring = g
            XCTAssertNil(sc_renderer_swap_ring(renderer, ring))
        }

        deinit {
            _ = sc_renderer_swap_ring(renderer, nil)
            sc_renderer_destroy(renderer)
            sc_ring_destroy(ring)
        }

        /// Local ns at which output frame `frame` reaches the hardware.
        func outputTime(ofFrame frame: Int64) -> Int64 {
            RendererTests.t0 + Int64((Double(frame) * 1e9 / (outRate * (1 + deviceSkew))).rounded())
        }

        func setSegments(_ segments: [sc_segment]) {
            var tl = sc_timeline()
            tl.count = UInt32(segments.count)
            withUnsafeMutablePointer(to: &tl.segments) { tuple in
                let p = UnsafeMutableRawPointer(tuple).assumingMemoryBound(to: sc_segment.self)
                for (i, s) in segments.enumerated() { p[i] = s }
            }
            sc_renderer_set_timeline(renderer, &tl)
        }

        /// Writes frames [start, start+frames) with (left(f), right(f)).
        func fill(from start: Int64, frames: Int, _ sample: (Int64) -> (Float, Float)) {
            var block = [Float](repeating: 0, count: 2 * 8_192)
            var f = start
            let end = start + Int64(frames)
            while f < end {
                let n = Int(min(8_192, end - f))
                for i in 0..<n {
                    let (l, r) = sample(f + Int64(i))
                    block[2 * i] = l
                    block[2 * i + 1] = r
                }
                let appended = block.withUnsafeBufferPointer { sc_ring_write_f32(ring, f, $0.baseAddress, UInt32(n)) }
                XCTAssertEqual(appended, UInt32(n))
                f += Int64(n)
            }
        }

        /// The device output stops for `frames` frames (e.g. the output unit restarts): time moves on.
        func skip(frames: Int64) {
            outFrame += frames
        }

        /// Renders `total` frames in callbacks of `blockSize`; returns planar output.
        @discardableResult
        func render(_ total: Int, blockSize: Int = 512, afterEach: ((sc_render_stats) -> Void)? = nil) -> (l: [Float], r: [Float]) {
            var left = [Float](repeating: .nan, count: total)
            var right = [Float](repeating: .nan, count: total)
            var done = 0
            while done < total {
                let n = min(blockSize, total - done)
                let time = outputTime(ofFrame: outFrame)
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        sc_renderer_render(renderer, time, UInt32(n), l.baseAddress! + done, r.baseAddress! + done)
                    }
                }
                done += n
                outFrame += Int64(n)
                if let afterEach { afterEach(stats()) }
            }
            return (left, right)
        }

        func stats() -> sc_render_stats {
            var s = sc_render_stats()
            sc_renderer_get_stats(renderer, &s)
            return s
        }
    }

    private func segment(id: UInt64, start: Int64, end: Int64 = Int64.max, anchorNs: Int64 = RendererTests.t0,
                         anchorFrame: Double? = nil, framesPerNs: Double = 44_100e-9) -> sc_segment {
        sc_segment(id: id, startFrame: start, endFrame: end, anchorLocalNs: anchorNs,
                   anchorFrame: anchorFrame ?? Double(start), framesPerNs: framesPerNs)
    }

    /// Error power relative to signal power, in dB, over output indices `range`.
    private func errorDB(_ out: [Float], _ range: Range<Int>, expected: (Int) -> Double) -> Double {
        var e = 0.0, s = 0.0
        for j in range {
            let x = expected(j)
            e += pow(Double(out[j]) - x, 2)
            s += x * x
        }
        return 10 * log10(e / s)
    }

    private func maxStep(_ x: [Float], _ range: Range<Int>) -> Float {
        var m: Float = 0
        for j in range.dropFirst() { m = max(m, abs(x[j] - x[j - 1])) }
        return m
    }

    // MARK: - (1) Identity mapping

    func testIdentityMappingReproducesTheSignal() {
        let h = Harness()
        let w = 2 * Double.pi * 1_000 / 44_100
        h.fill(from: 0, frames: 3 * 44_100) { f in
            (Float(0.5 * sin(w * Double(f))), Float(0.5 * cos(w * Double(f))))
        }
        h.setSegments([segment(id: 1, start: 0)])
        let out = h.render(2 * 44_100)

        let range = 2_000..<out.l.count
        let dbL = errorDB(out.l, range) { 0.5 * sin(w * Double($0)) }
        let dbR = errorDB(out.r, range) { 0.5 * cos(w * Double($0)) }
        XCTAssertLessThan(dbL, -60, "left error \(dbL) dB")
        XCTAssertLessThan(dbR, -60, "right error \(dbR) dB")

        let stats = h.stats()
        XCTAssertTrue(stats.playing)
        XCTAssertEqual(stats.segmentId, 1)
        XCTAssertLessThan(abs(stats.errorNs), 1_000)
        XCTAssertEqual(stats.jumps, 0)
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertEqual(stats.callbacks, UInt64((2 * 44_100 + 511) / 512))
        XCTAssertEqual(stats.positionFrame, Double(2 * 44_100), accuracy: 0.01)
        XCTAssertEqual(stats.peakLeft, 0.5, accuracy: 0.01)
        XCTAssertEqual(h.stats().peakLeft, stats.peakLeft, "reading the peak meters is non-destructive")
    }

    func testCallbacksLargerThanMaxFramesAreRenderedInChunks() {
        let h = Harness(maxFrames: 100)
        let w = 2 * Double.pi * 1_000 / 44_100
        h.fill(from: 0, frames: 2 * 44_100) { f in
            let v = Float(0.5 * sin(w * Double(f)))
            return (v, v)
        }
        h.setSegments([segment(id: 1, start: 0)])
        let out = h.render(44_100, blockSize: 512)
        let db = errorDB(out.l, 2_000..<out.l.count) { 0.5 * sin(w * Double($0)) }
        XCTAssertLessThan(db, -60, "error \(db) dB")
        XCTAssertEqual(h.stats().callbacks, UInt64((44_100 + 511) / 512), "one callback per render call")
        XCTAssertEqual(h.stats().jumps, 0)
    }

    func testLatencyAndTrimShiftTheContent() {
        let h = Harness()
        let w = 2 * Double.pi * 440 / 44_100
        h.fill(from: 0, frames: 3 * 44_100) { f in
            let v = Float(0.5 * sin(w * Double(f)))
            return (v, v)
        }
        h.setSegments([segment(id: 1, start: 0)])
        sc_renderer_set_output_latency_ns(h.renderer, 5_000_000)
        sc_renderer_set_trim_ns(h.renderer, 2_000_000)  // plays 2 ms later => content leads by 3 ms
        let out = h.render(44_100)
        let shift = 0.003 * 44_100
        let db = errorDB(out.l, 2_000..<out.l.count) { 0.5 * sin(w * (Double($0) + shift)) }
        XCTAssertLessThan(db, -60, "error \(db) dB")
    }

    // MARK: - (2) Skew

    private func runSkew(deviceSkew: Double) -> (final: sc_render_stats, maxAfter30s: Double) {
        let h = Harness()
        h.deviceSkew = deviceSkew
        let fpns = 44_100e-9 * (1 + 100e-6)
        h.fill(from: 0, frames: 34 * 44_100) { _ in (0.1, 0.1) }
        h.setSegments([segment(id: 1, start: 0, framesPerNs: fpns)])
        h.render(30 * 44_100)
        var worst = 0.0
        h.render(2 * 44_100) { worst = max(worst, abs($0.errorNs)) }
        return (h.stats(), worst)
    }

    func testSegmentSkewIsTrackedByFeedForward() {
        let (stats, worst) = runSkew(deviceSkew: 0)
        XCTAssertLessThan(worst, 20_000, "|error| after 30 s: \(worst) ns")
        XCTAssertTrue(stats.playing)
        XCTAssertEqual(stats.jumps, 0)
        XCTAssertEqual(stats.underruns, 0)
    }

    func testServoConvergesOnDeviceClockMismatch() {
        // The DAC runs 20 ppm fast relative to the local clock. The device-rate feed-forward measures
        // that; correctionPpm is the total correction against the nominal ratio (feed-forward + servo).
        let (stats, worst) = runSkew(deviceSkew: 20e-6)
        XCTAssertLessThan(worst, 20_000, "|error| after 30 s: \(worst) ns")
        XCTAssertEqual(stats.correctionPpm, -20, accuracy: 2)
        XCTAssertEqual(stats.jumps, 0)
        XCTAssertEqual(stats.underruns, 0)
    }

    func testLargeErrorJumpsWithCrossfade() {
        let h = Harness()
        let w = 2 * Double.pi * 440 / 44_100
        h.fill(from: 0, frames: 4 * 44_100) { f in
            let v = Float(0.5 * sin(w * Double(f)))
            return (v, v)
        }
        h.setSegments([segment(id: 1, start: 0)])
        h.render(44_100)
        // Re-anchor the same segment 20 ms later: beyond the 8 ms servo range. The content jumps
        // by 8.8 cycles of 440 Hz, so an un-crossfaded jump would be a large discontinuity.
        h.setSegments([segment(id: 1, start: 0, anchorNs: RendererTests.t0 + 20_000_000, anchorFrame: 0)])
        let out = h.render(44_100)
        let stats = h.stats()
        XCTAssertEqual(stats.jumps, 1)
        XCTAssertLessThan(abs(stats.errorNs), 1_000)
        // Natural max step of the sine is 0.5 * w = 0.031; the 256-frame crossfade adds <= 1/256.
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.04, "jump must be crossfaded")
        let shifted = errorDB(out.l, 2_000..<out.l.count) { 0.5 * sin(w * (Double($0 + 44_100) - 882)) }
        XCTAssertLessThan(shifted, -60, "after the jump the content follows the new anchor")
    }

    // MARK: - (3) Sample-accurate segment start

    func testSegmentStartingMidCallbackStartsAtTheExactFrame() {
        let h = Harness()
        h.fill(from: 0, frames: 20_000) { _ in (0.5, 0.5) }
        let startIndex = 300.4
        let anchor = RendererTests.t0 + Int64((startIndex * 1e9 / 44_100).rounded())
        h.setSegments([segment(id: 7, start: 1_000, anchorNs: anchor)])
        let out = h.render(1_024, blockSize: 1_024)
        let first = out.l.firstIndex { $0 != 0 } ?? -1
        XCTAssertTrue((300...302).contains(first), "first non-zero sample at \(first), expected 301")
        XCTAssertTrue(out.l[0..<300].allSatisfy { $0 == 0 })
        XCTAssertEqual(Double(out.l[1_000]), 0.5, accuracy: 1e-3)
        XCTAssertEqual(h.stats().segmentId, 7)
    }

    func testBackToBackSegmentsNeverPlayTheSkippedFrames() {
        let h = Harness()
        // [0, 10k): +0.5, [10k, 50k): 0.9 (skipped by a seek), [50k, ...): -0.5
        h.fill(from: 0, frames: 100_000) { f in
            let v: Float = f < 10_000 ? 0.5 : (f < 50_000 ? 0.9 : -0.5)
            return (v, v)
        }
        let switchNs = RendererTests.t0 + Int64((10_000 * 1e9 / 44_100).rounded())
        h.setSegments([
            segment(id: 1, start: 0, end: 10_000),
            segment(id: 2, start: 50_000, anchorNs: switchNs),
        ])
        let out = h.render(20_000)
        XCTAssertLessThanOrEqual(out.l.map { abs($0) }.max() ?? 1, 0.56)
        XCTAssertTrue(out.l[0..<10_000].allSatisfy { $0 >= 0 })
        XCTAssertTrue(out.l[10_001..<20_000].allSatisfy { $0 <= 0 })
        XCTAssertEqual(Double(out.l[9_000]), 0.5, accuracy: 1e-3)
        XCTAssertEqual(Double(out.l[12_000]), -0.5, accuracy: 1e-3)
        XCTAssertLessThan(abs(out.l[10_000]), 0.01)
        XCTAssertEqual(h.stats().segmentId, 2)
    }

    // MARK: - (4) Segment end

    func testSegmentEndFadesToExactlyZero() {
        let h = Harness()
        h.fill(from: 0, frames: 40_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0, end: 20_000)])
        let out = h.render(30_000)
        XCTAssertTrue(out.l[20_000...].allSatisfy { $0 == 0 }, "nothing after endFrame")
        XCTAssertTrue(out.r[20_000...].allSatisfy { $0 == 0 })
        XCTAssertEqual(Double(out.l[19_000]), 0.5, accuracy: 1e-3)
        XCTAssertLessThan(abs(out.l[19_999]), 0.005)
        // 10 ms fade-out envelope (441 frames), allowing for the sinc's step-response overshoot.
        for j in (20_000 - 441)..<20_000 {
            XCTAssertLessThanOrEqual(abs(out.l[j]), 0.5 * Float(20_000 - j) / 441 * 1.15 + 1e-6, "frame \(j)")
        }
        let stats = h.stats()
        XCTAssertFalse(stats.playing)
        XCTAssertEqual(stats.segmentId, 0)
        XCTAssertTrue(stats.positionFrame.isNaN)
        XCTAssertEqual(stats.underruns, 0)
    }

    // MARK: - (5) Underrun and recovery

    func testUnderrunOutputsSilenceAndRecovers() {
        let h = Harness()
        h.fill(from: 0, frames: 10_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        let first = h.render(15_000)
        XCTAssertTrue(first.l[10_000...].allSatisfy { $0 == 0 })
        var stats = h.stats()
        XCTAssertGreaterThan(stats.underruns, 0)
        XCTAssertFalse(stats.playing)

        h.fill(from: 10_000, frames: 50_000) { _ in (0.5, 0.5) }
        let underrunsBefore = stats.underruns
        let second = h.render(10_000)
        stats = h.stats()
        XCTAssertTrue(stats.playing)
        XCTAssertEqual(stats.underruns, underrunsBefore)
        XCTAssertEqual(Double(second.l[9_999]), 0.5, accuracy: 1e-3)
        XCTAssertLessThan(maxStep(second.l, 0..<second.l.count), 0.01, "recovery fades in")
    }

    // MARK: - (6) Channel modes, volume, mute

    func testChannelModesVolumeAndMute() {
        let h = Harness()
        h.fill(from: 0, frames: 200_000) { _ in (0.5, -0.25) }
        h.setSegments([segment(id: 1, start: 0)])
        h.render(4_410)

        let expected: [(sc_channel_mode, Float, Float)] = [
            (SC_CHANNELS_STEREO, 0.5, -0.25),
            (SC_CHANNELS_LEFT, 0.5, 0.5),
            (SC_CHANNELS_RIGHT, -0.25, -0.25),
            (SC_CHANNELS_MONO, 0.125, 0.125),
            (SC_CHANNELS_SWAP, -0.25, 0.5),
        ]
        for (mode, l, r) in expected {
            sc_renderer_set_channel_mode(h.renderer, mode)
            let out = h.render(512)
            XCTAssertEqual(out.l[0], l, accuracy: 1e-4, "mode \(mode.rawValue)")
            XCTAssertEqual(out.r[511], r, accuracy: 1e-4, "mode \(mode.rawValue)")
        }
        sc_renderer_set_channel_mode(h.renderer, SC_CHANNELS_STEREO)
        h.render(512)

        sc_renderer_set_volume(h.renderer, 0.5)
        var out = h.render(2_048)
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.01)
        XCTAssertEqual(out.l.last!, 0.25, accuracy: 1e-4)

        sc_renderer_set_muted(h.renderer, true)
        out = h.render(2_048)
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.01)
        XCTAssertEqual(out.l.last!, 0)
        XCTAssertEqual(out.r.last!, 0)

        // One-frame callbacks: the ramps are rate limited, never a hard step.
        sc_renderer_set_muted(h.renderer, false)
        out = h.render(1_024, blockSize: 1)
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.01)
        XCTAssertEqual(out.l.last!, 0.25, accuracy: 1e-4)

        sc_renderer_set_volume(h.renderer, 1)
        out = h.render(1_024, blockSize: 1)
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.01)
        XCTAssertEqual(out.l.last!, 0.5, accuracy: 1e-4)
    }

    // MARK: - (7) Ring detach

    func testSwapRingToNullIsSilent() {
        let h = Harness()
        h.fill(from: 0, frames: 100_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        XCTAssertEqual(h.render(4_410).l.last!, 0.5, accuracy: 1e-3)

        XCTAssertEqual(sc_renderer_swap_ring(h.renderer, nil), h.ring)
        let silent = h.render(4_410)
        XCTAssertTrue(silent.l.allSatisfy { $0 == 0 } && silent.r.allSatisfy { $0 == 0 })
        XCTAssertFalse(h.stats().playing)
        XCTAssertTrue(h.stats().positionFrame.isNaN)

        XCTAssertNil(sc_renderer_swap_ring(h.renderer, h.ring))
        let back = h.render(4_410)
        XCTAssertEqual(back.l.last!, 0.5, accuracy: 1e-3)
        XCTAssertLessThan(maxStep(back.l, 0..<back.l.count), 0.01, "re-attach fades in")
    }

    func testEmptyTimelineIsSilent() {
        let h = Harness()
        h.fill(from: 0, frames: 10_000) { _ in (0.5, 0.5) }
        let out = h.render(2_048)
        XCTAssertTrue(out.l.allSatisfy { $0 == 0 })
        XCTAssertFalse(h.stats().playing)
        XCTAssertEqual(h.stats().segmentId, 0)
    }

    // MARK: - (8) Rate conversion

    func testStreamAt48kRendersCorrectlyAt44k() {
        let h = Harness(outRate: 44_100, streamRate: 48_000)
        let w = 2 * Double.pi * 1_000 / 48_000
        h.fill(from: 0, frames: 3 * 48_000) { f in
            (Float(0.5 * sin(w * Double(f))), Float(0.5 * cos(w * Double(f))))
        }
        h.setSegments([segment(id: 1, start: 0, framesPerNs: 48_000e-9)])
        let out = h.render(2 * 44_100)
        let wOut = 2 * Double.pi * 1_000 / 44_100
        let dbL = errorDB(out.l, 2_000..<out.l.count) { 0.5 * sin(wOut * Double($0)) }
        let dbR = errorDB(out.r, 2_000..<out.r.count) { 0.5 * cos(wOut * Double($0)) }
        XCTAssertLessThan(dbL, -60, "left error \(dbL) dB")
        XCTAssertLessThan(dbR, -60, "right error \(dbR) dB")
        XCTAssertEqual(h.stats().positionFrame, 2 * 48_000, accuracy: 0.05)
    }

    // MARK: - AU callback

    private enum AULayout { case interleavedStereo, interleavedMono, planar }

    /// sc_renderer_au_callback must produce exactly what sc_renderer_render produces for the same time.
    private func checkAUCallback(_ layout: AULayout) {
        let direct = Harness()
        let viaAU = Harness()
        let w = 2 * Double.pi * 700 / 44_100
        let sample: (Int64) -> (Float, Float) = { f in
            (Float(0.5 * sin(w * Double(f))), Float(0.25 * cos(w * Double(f))))
        }
        let hostTime = mach_absolute_time()
        let startNs = sc_ticks_to_ns(hostTime)
        for h in [direct, viaAU] {
            h.fill(from: 0, frames: 44_100, sample)
            h.setSegments([segment(id: 1, start: 0, anchorNs: startNs - 100_000_000, anchorFrame: 0)])
        }

        let frames = 1_024
        var l = [Float](repeating: 0, count: frames), r = [Float](repeating: 0, count: frames)
        sc_renderer_render(direct.renderer, startNs, UInt32(frames), &l, &r)
        XCTAssertGreaterThan(l.map { abs($0) }.max() ?? 0, 0.4)

        var stamp = AudioTimeStamp()
        stamp.mHostTime = hostTime
        stamp.mFlags = .hostTimeValid
        var flags = AudioUnitRenderActionFlags()
        let channels = layout == .interleavedMono ? 1 : 2
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: channels * frames)
        defer { samples.deallocate() }
        let abl = AudioBufferList.allocate(maximumBuffers: layout == .planar ? 2 : 1)
        defer { free(abl.unsafeMutablePointer) }
        let bytesPerChannel = UInt32(frames * MemoryLayout<Float>.size)
        if layout == .planar {
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytesPerChannel, mData: samples)
            abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytesPerChannel, mData: samples + frames)
        } else {
            abl[0] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(channels) * bytesPerChannel,
                                 mData: samples)
        }
        let status = sc_renderer_au_callback(UnsafeMutableRawPointer(viaAU.renderer), &flags, &stamp, 0,
                                             UInt32(frames), abl.unsafeMutablePointer)
        XCTAssertEqual(status, noErr)

        var mismatches = 0
        for i in 0..<frames {
            switch layout {
            case .interleavedStereo:
                if samples[2 * i] != l[i] || samples[2 * i + 1] != r[i] { mismatches += 1 }
            case .interleavedMono:
                if samples[i] != 0.5 * (l[i] + r[i]) { mismatches += 1 }
            case .planar:
                if samples[i] != l[i] || samples[frames + i] != r[i] { mismatches += 1 }
            }
        }
        XCTAssertEqual(mismatches, 0, "\(layout)")
        XCTAssertEqual(viaAU.stats().callbacks, 1)
    }

    func testAUCallbackInterleavedStereo() { checkAUCallback(.interleavedStereo) }
    func testAUCallbackInterleavedMono() { checkAUCallback(.interleavedMono) }
    func testAUCallbackPlanar() { checkAUCallback(.planar) }

    // MARK: - Concurrency smoke test

    func testSwapsWhileRenderingAreSafe() {
        let h = Harness()
        h.fill(from: 0, frames: 500_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        let renderer = h.renderer
        let stop = RenderStopFlag()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            var l = [Float](repeating: 0, count: 512), r = [Float](repeating: 0, count: 512)
            var frame: Int64 = 0
            while !stop.isSet {
                let time = RendererTests.t0 + Int64(Double(frame) * 1e9 / 44_100)
                sc_renderer_render(renderer, time, 512, &l, &r)
                frame += 512
            }
            finished.signal()
        }
        thread.start()
        for i in 0..<100 {
            _ = sc_renderer_swap_ring(renderer, i % 2 == 0 ? nil : h.ring)
            sc_renderer_set_stream_rate(renderer, i % 3 == 0 ? 48_000 : 44_100)
            h.setSegments([segment(id: UInt64(i % 4), start: 0)])
        }
        _ = sc_renderer_swap_ring(renderer, h.ring)
        stop.set()
        finished.wait()
        XCTAssertGreaterThan(h.stats().callbacks, 0)
    }

    // MARK: - (9) Peak meters

    func testPeakMetersHoldThenDecayAndReadingIsNonDestructive() {
        let h = Harness()
        h.fill(from: 0, frames: 44_100) { _ in (0.8, 0.4) }
        h.setSegments([segment(id: 1, start: 0, end: 4_410)])  // a 100 ms burst
        h.render(4_410 + 512)
        let first = h.stats(), second = h.stats()
        XCTAssertEqual(first.peakLeft, 0.8, accuracy: 0.02)
        XCTAssertEqual(first.peakRight, 0.4, accuracy: 0.02)
        XCTAssertEqual(second.peakLeft, first.peakLeft, "a second poller sees the same peak")
        XCTAssertEqual(second.peakRight, first.peakRight)

        // Held long enough for a 4 Hz poller to see it at full height...
        h.render(Int(0.2 * 44_100))
        XCTAssertEqual(h.stats().peakLeft, 0.8, accuracy: 0.02)
        // ...then released.
        h.render(Int(1.5 * 44_100))
        let released = h.stats()
        XCTAssertLessThan(released.peakLeft, 0.08)
        XCTAssertLessThan(released.peakRight, 0.04)
    }

    // MARK: - (10) Fade-out instead of a hard cut

    func testRemovingThePlayingSegmentFadesOut() {
        let h = Harness()
        h.fill(from: 0, frames: 100_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        let before = h.render(10_000)
        // E.g. a Speaker that lost its Host publishes an empty timeline.
        h.setSegments([])
        let out = h.render(2_048)
        let tail = 441  // 10 ms at 44.1 kHz
        XCTAssertEqual(Double(out.l[0]), 0.5, accuracy: 0.01, "keeps playing from the ring")
        XCTAssertLessThan(abs(out.l[0] - before.l.last!), 0.01)
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.5 / Float(tail) * 1.5)
        for j in 1..<tail { XCTAssertLessThanOrEqual(out.l[j], out.l[j - 1], "frame \(j)") }
        XCTAssertEqual(Double(out.l[tail / 2]), 0.25, accuracy: 0.01)
        XCTAssertTrue(out.l[tail...].allSatisfy { $0 == 0 } && out.r[tail...].allSatisfy { $0 == 0 })
        XCTAssertFalse(h.stats().playing)
        XCTAssertEqual(h.stats().underruns, 0)
    }

    func testReplacingThePlayingSegmentCrossfades() {
        let h = Harness()
        h.fill(from: 0, frames: 300_000) { f in f < 100_000 ? (0.5, 0.5) : (-0.5, -0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        let before = h.render(10_000)
        // The timeline is replaced by a segment that is already under way (late timeline, reconnect):
        // the old one fades out while the new one fades in, instead of cut + fade-in.
        h.setSegments([segment(id: 2, start: 150_000, anchorNs: h.outputTime(ofFrame: h.outFrame) - 50_000_000)])
        let out = h.render(4_096)
        XCTAssertLessThan(abs(out.l[0] - before.l.last!), 0.01, "no cut at the switch")
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.01)
        XCTAssertEqual(Double(out.l.last!), -0.5, accuracy: 1e-3)
        XCTAssertEqual(h.stats().segmentId, 2)
    }

    func testDetachingThePlayingRingFadesOutBeforeSwapReturns() {
        let h = Harness()
        h.fill(from: 0, frames: 1_500_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        let renderer = h.renderer
        let capacity = 60 * 44_100
        let outL = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let outR = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer {
            outL.deallocate()
            outR.deallocate()
        }
        let progress = RenderProgress()
        let finished = DispatchSemaphore(value: 0)
        // The output thread renders until it has produced 1 s of silence after the swap began.
        let thread = Thread {
            var frame = 0
            var silentRun = 0
            while frame + 512 <= capacity && !progress.stopRequested {
                let time = RendererTests.t0 + Int64((Double(frame) * 1e9 / 44_100).rounded())
                sc_renderer_render(renderer, time, 512, outL + frame, outR + frame)
                if progress.swapStarted {
                    silentRun = (0..<512).allSatisfy { outL[frame + $0] == 0 } ? silentRun + 512 : 0
                }
                frame += 512
                progress.rendered = frame
                if silentRun >= 44_100 { break }
                usleep(50)
            }
            finished.signal()
        }
        thread.start()
        let deadline = Date().addingTimeInterval(10)
        while progress.rendered < 44_100 && Date() < deadline { usleep(1_000) }
        progress.swapStarted = true
        XCTAssertEqual(sc_renderer_swap_ring(renderer, nil), h.ring)
        let renderedAtReturn = progress.rendered
        progress.stopRequested = true
        finished.wait()
        let rendered = progress.rendered

        let left = Array(UnsafeBufferPointer(start: outL, count: rendered))
        XCTAssertEqual(Double(left[44_000]), 0.5, accuracy: 1e-3)
        guard let fadeStart = left.indices.first(where: { $0 > 44_000 && left[$0] < 0.499 }) else {
            return XCTFail("never faded out")
        }
        XCTAssertLessThan(maxStep(left, 44_000..<rendered), 0.5 / 441 * 1.5, "faded, not cut")
        XCTAssertLessThanOrEqual(fadeStart + 441, renderedAtReturn, "swap returned only after the fade-out")
        XCTAssertTrue(left[(fadeStart + 441)...].allSatisfy { $0 == 0 })
        XCTAssertFalse(h.stats().playing)
    }

    func testSwappingToAnotherRingWhilePlayingFadesOutThenResumes() {
        let h = Harness()
        h.fill(from: 0, frames: 1_500_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        guard let other = sc_ring_create(21) else { return XCTFail("allocation") }
        defer { sc_ring_destroy(other) }
        let block = [Float](repeating: 0.5, count: 2 * 8_192)
        for start in stride(from: Int64(0), to: 1_500_000, by: 8_192) {
            _ = block.withUnsafeBufferPointer { sc_ring_write_f32(other, start, $0.baseAddress, 8_192) }
        }

        let renderer = h.renderer
        let capacity = 60 * 44_100
        let outL = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let outR = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer {
            outL.deallocate()
            outR.deallocate()
        }
        let progress = RenderProgress()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            var frame = 0
            while frame + 512 <= capacity && !progress.stopRequested {
                let time = RendererTests.t0 + Int64((Double(frame) * 1e9 / 44_100).rounded())
                sc_renderer_render(renderer, time, 512, outL + frame, outR + frame)
                frame += 512
                progress.rendered = frame
                usleep(50)
            }
            finished.signal()
        }
        thread.start()
        let deadline = Date().addingTimeInterval(10)
        while progress.rendered < 44_100 && Date() < deadline { usleep(1_000) }
        XCTAssertEqual(sc_renderer_swap_ring(renderer, other), h.ring)
        let swappedAt = progress.rendered
        while progress.rendered < swappedAt + 22_050 && Date() < deadline { usleep(1_000) }
        progress.stopRequested = true
        finished.wait()
        let rendered = progress.rendered

        let left = Array(UnsafeBufferPointer(start: outL, count: rendered))
        guard let fadeStart = left.indices.first(where: { $0 > 44_000 && left[$0] < 0.499 }) else {
            return XCTFail("never faded out")
        }
        XCTAssertLessThanOrEqual(fadeStart, swappedAt)
        XCTAssertLessThan(maxStep(left, 44_000..<rendered), 0.01, "fade-out, then fade-in: no cut")
        XCTAssertEqual(Double(left[rendered - 1]), 0.5, accuracy: 1e-3, "plays on from the new ring")
        let stats = h.stats()
        XCTAssertTrue(stats.playing)
        XCTAssertEqual(stats.jumps, 0)
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertEqual(sc_renderer_swap_ring(renderer, nil), other)
    }

    func testDetachingAfterTheOutputStoppedDoesNotWait() {
        let h = Harness()
        h.fill(from: 0, frames: 100_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        h.render(4_410)
        XCTAssertTrue(h.stats().playing)
        usleep(100_000)  // the output unit stopped mid-playback: no callback will answer a fade request
        let clock = ContinuousClock()
        var old: OpaquePointer?
        let elapsed = clock.measure { old = sc_renderer_swap_ring(h.renderer, nil) }
        XCTAssertEqual(old, h.ring)
        XCTAssertLessThan(elapsed, .milliseconds(50))
    }

    // MARK: - (11) Reset

    func testResetStateRestartsWithAFadeInInsteadOfAJump() {
        let h = Harness()
        h.fill(from: 0, frames: 200_000) { _ in (0.5, 0.5) }
        h.setSegments([segment(id: 1, start: 0)])
        h.render(44_100)
        let before = h.stats()
        // The output unit is restarted: the renderer is reset and callbacks resume 100 ms later.
        sc_renderer_reset_state(h.renderer)
        h.skip(frames: 4_410)
        let out = h.render(4_410)
        let stats = h.stats()
        XCTAssertLessThan(abs(out.l[0]), 0.01, "fades in from silence")
        XCTAssertLessThan(maxStep(out.l, 0..<out.l.count), 0.01)
        XCTAssertEqual(Double(out.l.last!), 0.5, accuracy: 1e-3)
        XCTAssertEqual(stats.jumps, before.jumps, "a reset restart is not a jump")
        XCTAssertTrue(stats.playing)
        XCTAssertLessThan(abs(stats.errorNs), 1_000)
        XCTAssertEqual(stats.callbacks, before.callbacks + UInt64((4_410 + 511) / 512), "cumulative stats are kept")
    }

    // MARK: - (12) Single render thread

    /// Two threads rendering the same renderer break the contract; the overlapping call must be turned
    /// away (silence) instead of racing the swap protocol, which would let swap_ring return while the
    /// other thread still reads the old ring. Smoke test: the rings are large allocations that are
    /// unmapped when destroyed, so a read after swap_ring returned is likely to crash.
    func testOverlappingRenderCallsAreTurnedAway() {
        guard let renderer = sc_renderer_create(44_100, 44_100, 4_096) else { return XCTFail("allocation") }
        defer { sc_renderer_destroy(renderer) }
        var tl = sc_timeline()
        tl.count = 1
        tl.segments.0 = segment(id: 1, start: 0)
        sc_renderer_set_timeline(renderer, &tl)
        let block = [Float](repeating: 0.5, count: 2 * 65_536)
        func freshRing() -> OpaquePointer {
            guard let ring = sc_ring_create(20) else { fatalError("allocation") }
            _ = block.withUnsafeBufferPointer { sc_ring_write_f32(ring, 0, $0.baseAddress, 65_536) }
            return ring
        }
        _ = sc_renderer_swap_ring(renderer, freshRing())

        let stop = RenderStopFlag()
        let progress = RenderProgress()
        let finished = DispatchSemaphore(value: 0)
        for _ in 0..<2 {
            Thread {
                var l = [Float](repeating: 0, count: 512), r = [Float](repeating: 0, count: 512)
                var frame: Int64 = 0
                while !stop.isSet {
                    let time = RendererTests.t0 + Int64(Double(frame % 40_000) * 1e9 / 44_100)
                    sc_renderer_render(renderer, time, 512, &l, &r)
                    frame += 512
                    progress.rendered += 1
                }
                finished.signal()
            }.start()
        }
        let started = Date()
        while progress.rendered < 100 && Date().timeIntervalSince(started) < 10 { usleep(100) }
        var swaps = 0
        while Date().timeIntervalSince(started) < 0.5 || swaps < 50 {
            if let old = sc_renderer_swap_ring(renderer, freshRing()) { sc_ring_destroy(old) }
            swaps += 1
        }
        stop.set()
        finished.wait()
        finished.wait()
        if let old = sc_renderer_swap_ring(renderer, nil) { sc_ring_destroy(old) }
        var stats = sc_render_stats()
        sc_renderer_get_stats(renderer, &stats)
        XCTAssertGreaterThan(stats.callbacks, 0)
    }

    // MARK: - Performance

    func testRenderingIsFastEnough() {
        let h = Harness()
        let w = 2 * Double.pi * 1_000 / 44_100
        h.fill(from: 0, frames: 11 * 44_100) { f in
            let v = Float(0.5 * sin(w * Double(f)))
            return (v, v)
        }
        h.setSegments([segment(id: 1, start: 0)])
        let clock = ContinuousClock()
        let elapsed = clock.measure { h.render(10 * 44_100) }
        XCTAssertLessThan(elapsed, .milliseconds(500), "10 s of audio took \(elapsed)")
    }
}
