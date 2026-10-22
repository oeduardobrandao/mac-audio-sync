import XCTest
import Foundation
import AudioToolbox
import SyncCore

/// Long servo scenarios, rendered offline with synthetic timestamps (no hardware): the device-rate
/// feed-forward, the integrator's lifetime across segments/jumps/underruns, and anti-windup on phase
/// steps. Sync error is reported by the renderer itself (stats.errorNs, target - read position).
final class RendererDriftTests: XCTestCase {
    /// A simulated output device consuming `outRate * (1 + deviceSkew)` frames per local second in
    /// callbacks of `block` frames. The ring is kept filled 2 s ahead of playback with a constant signal.
    private final class DriftSim {
        static let t0: Int64 = 1_000_000_000_000

        let renderer: OpaquePointer
        let ring: OpaquePointer
        let outRate: Double
        let streamRate: Double
        let deviceSkew: Double
        var block = 512
        /// Added to every output timestamp; moving it forward simulates frames the device skipped.
        var timeShiftNs: Int64 = 0
        /// Drive sc_renderer_au_callback (host time + sample time) instead of sc_renderer_render.
        var viaAUCallback = false
        /// AU path only: a sample time that never advances, so the device rate cannot be measured.
        var frozenSampleTime = false
        /// Stop writing audio (the network stalls): playback underruns.
        var starved = false

        private(set) var outFrame: Int64 = 0
        private var written: Int64 = 0
        private var feedStream: Int64 = 0  // stream frame due at output frame `feedOut`
        private var feedOut: Int64 = 0
        private let left: UnsafeMutablePointer<Float>
        private let right: UnsafeMutablePointer<Float>
        private let abl: UnsafeMutableAudioBufferListPointer
        private let constant = [Float](repeating: 0.25, count: 2 * 8_192)
        private var timebase = mach_timebase_info_data_t()

        init(outRate: Double = 48_000, streamRate: Double = 48_000, deviceSkew: Double = 0) {
            guard let r = sc_renderer_create(outRate, streamRate, 4_096), let g = sc_ring_create(23) else {
                fatalError("allocation failed")
            }
            renderer = r
            ring = g
            self.outRate = outRate
            self.streamRate = streamRate
            self.deviceSkew = deviceSkew
            _ = sc_renderer_swap_ring(renderer, ring)
            left = .allocate(capacity: 4_096)
            right = .allocate(capacity: 4_096)
            abl = AudioBufferList.allocate(maximumBuffers: 2)
            mach_timebase_info(&timebase)
        }

        deinit {
            _ = sc_renderer_swap_ring(renderer, nil)
            sc_renderer_destroy(renderer)
            sc_ring_destroy(ring)
            left.deallocate()
            right.deallocate()
            free(abl.unsafeMutablePointer)
        }

        /// Local ns at which output frame `frame` reaches the hardware.
        func time(ofFrame frame: Int64) -> Int64 {
            Self.t0 + timeShiftNs + Int64((Double(frame) * 1e9 / (outRate * (1 + deviceSkew))).rounded())
        }

        var now: Int64 { time(ofFrame: outFrame) }

        func segment(id: UInt64, start: Int64, end: Int64 = Int64.max, anchorNs: Int64 = DriftSim.t0,
                     anchorFrame: Double? = nil) -> sc_segment {
            sc_segment(id: id, startFrame: start, endFrame: end, anchorLocalNs: anchorNs,
                       anchorFrame: anchorFrame ?? Double(start), framesPerNs: streamRate * 1e-9)
        }

        func publish(_ segments: [sc_segment]) {
            var tl = sc_timeline()
            tl.count = UInt32(segments.count)
            withUnsafeMutablePointer(to: &tl.segments) { tuple in
                let p = UnsafeMutableRawPointer(tuple).assumingMemoryBound(to: sc_segment.self)
                for (i, s) in segments.enumerated() { p[i] = s }
            }
            sc_renderer_set_timeline(renderer, &tl)
        }

        /// Stream frame `streamFrame` is due at output frame `outputFrame`; the ring is kept 2 s ahead.
        func feed(streamFrame: Int64, atOutputFrame outputFrame: Int64) {
            feedStream = streamFrame
            feedOut = outputFrame
            if written < streamFrame { written = streamFrame }
        }

        /// Pause → play, seek or skip as FileSource does it: the playing segment ends at the frame heard
        /// `leadNs` from now; a new one starts at the next unproduced frame, heard from then on.
        @discardableResult
        func startNewSegment(id: UInt64, previous: sc_segment, leadNs: Int64 = 250_000_000) -> sc_segment {
            let switchNs = now + leadNs
            let end = Int64((previous.anchorFrame + Double(switchNs - previous.anchorLocalNs) * previous.framesPerNs)
                .rounded(.down))
            let next = segment(id: id, start: written, anchorNs: switchNs)
            var ended = previous
            ended.endFrame = end
            publish([ended, next])
            feed(streamFrame: next.startFrame, atOutputFrame: outFrame + Int64(Double(leadNs) * 1e-9 * outRate))
            return next
        }

        private func fillAhead() {
            guard !starved else { return }
            let due = feedStream + Int64(Double(outFrame - feedOut) * streamRate / outRate)
            let target = due + Int64(2 * streamRate)
            constant.withUnsafeBufferPointer { src in
                while written < target {
                    let n = UInt32(min(8_192, target - written))
                    XCTAssertEqual(sc_ring_write_f32(ring, written, src.baseAddress, n), n)
                    written += Int64(n)
                }
            }
        }

        private func renderOne() {
            let t = time(ofFrame: outFrame)
            if viaAUCallback {
                var stamp = AudioTimeStamp()
                stamp.mHostTime = UInt64(t) * UInt64(timebase.denom) / UInt64(timebase.numer)
                stamp.mSampleTime = frozenSampleTime ? 0 : Double(outFrame)
                stamp.mFlags = [.hostTimeValid, .sampleTimeValid]
                let bytes = UInt32(block * MemoryLayout<Float>.size)
                abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: left)
                abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: right)
                var flags = AudioUnitRenderActionFlags()
                _ = sc_renderer_au_callback(UnsafeMutableRawPointer(renderer), &flags, &stamp, 0, UInt32(block),
                                            abl.unsafeMutablePointer)
            } else {
                sc_renderer_render(renderer, t, UInt32(block), left, right)
            }
            outFrame += Int64(block)
        }

        struct Trace {
            /// Largest |error| while playing, after `from`.
            var peak = 0.0
            var maxPositive = 0.0
            var maxNegative = 0.0
            /// Seconds into the run of the last playing callback with |error| > threshold; nil if none.
            var lastAbove: Double?
            var final = sc_render_stats()
        }

        /// Renders `seconds` of output; error statistics cover playing callbacks from `from` seconds on.
        @discardableResult
        func run(seconds: Double, threshold: Double = 20_000, from: Double = 0) -> Trace {
            var trace = Trace()
            let total = Int64(seconds * outRate)
            var done: Int64 = 0
            while done < total {
                fillAhead()
                renderOne()
                done += Int64(block)
                sc_renderer_get_stats(renderer, &trace.final)
                let t = Double(done) / outRate
                guard trace.final.playing, t >= from else { continue }
                let e = trace.final.errorNs
                trace.peak = max(trace.peak, abs(e))
                trace.maxPositive = max(trace.maxPositive, e)
                trace.maxNegative = min(trace.maxNegative, e)
                if abs(e) > threshold { trace.lastAbove = t }
            }
            return trace
        }
    }

    // MARK: - Device-rate feed-forward

    /// Acceptance: the DAC runs 80 ppm off the local clock and playback starts on the very first
    /// callback (nothing measured yet). After 2 s the error stays below 20 µs, without jumps.
    func testDeviceClock80ppmOffStaysWithin20usAfterTheFirst2s() {
        for (outRate, streamRate) in [(48_000.0, 48_000.0), (48_000.0, 44_100.0)] {
            for skew in [80e-6, -80e-6] {
                let label = "\(Int(streamRate)) → \(Int(outRate)) Hz, device \(skew * 1e6) ppm"
                let sim = DriftSim(outRate: outRate, streamRate: streamRate, deviceSkew: skew)
                sim.publish([sim.segment(id: 1, start: 0)])
                let trace = sim.run(seconds: 40, from: 2)
                XCTAssertLessThan(trace.peak, 20_000, label)
                XCTAssertTrue(trace.final.playing, label)
                XCTAssertEqual(trace.final.jumps, 0, label)
                XCTAssertEqual(trace.final.underruns, 0, label)
                XCTAssertEqual(trace.final.correctionPpm, -skew * 1e6, accuracy: 1, label)
            }
        }
    }

    /// The usual case: the output runs (silently) before playback starts, so the device rate is known.
    func testPlaybackStartingAfterSilenceHasNoDriftTransient() {
        for skew in [80e-6, -200e-6] {
            let sim = DriftSim(outRate: 48_000, streamRate: 44_100, deviceSkew: skew)
            sim.publish([sim.segment(id: 1, start: 0, anchorNs: DriftSim.t0 + 1_000_000_000)])
            let trace = sim.run(seconds: 30)
            XCTAssertLessThan(trace.peak, 2_000, "device \(skew * 1e6) ppm")
            XCTAssertEqual(trace.final.jumps, 0)
        }
    }

    func testNewSegmentAfterConvergenceHasNoTransient() {
        let sim = DriftSim(outRate: 48_000, streamRate: 44_100, deviceSkew: 80e-6)
        let first = sim.segment(id: 1, start: 0)
        sim.publish([first])
        sim.run(seconds: 20)
        sim.startNewSegment(id: 2, previous: first)
        let trace = sim.run(seconds: 20, from: 0.3)
        XCTAssertEqual(trace.final.segmentId, 2)
        XCTAssertLessThan(trace.peak, 5_000)
        XCTAssertEqual(trace.final.jumps, 0)
    }

    // MARK: - Integrator lifetime

    /// When the device rate cannot be measured (no usable sample time), the integrator learns the drift;
    /// that is a property of the device, so it must survive new segments, underruns and jumps, and only
    /// sc_renderer_reset_state clears it.
    func testIntegratorKeepsTheLearnedDriftUntilReset() {
        let sim = DriftSim(outRate: 48_000, streamRate: 48_000, deviceSkew: 80e-6)
        sim.viaAUCallback = true
        sim.frozenSampleTime = true
        let first = sim.segment(id: 1, start: 0)
        sim.publish([first])
        let learning = sim.run(seconds: 60)
        XCTAssertGreaterThan(learning.peak, 100_000, "the servo alone has to learn 80 ppm (2.5·δ transient)")
        XCTAssertLessThan(sim.run(seconds: 5).peak, 5_000, "converged")
        XCTAssertEqual(sim.run(seconds: 1).final.correctionPpm, -80, accuracy: 2)

        // New segment (pause → play, seek, skip).
        let second = sim.startNewSegment(id: 2, previous: first)
        var trace = sim.run(seconds: 20, from: 0.3)
        XCTAssertEqual(trace.final.segmentId, 2)
        XCTAssertLessThan(trace.peak, 10_000, "new segment")

        // The network stalls longer than the 2 s buffer, then catches up.
        sim.starved = true
        trace = sim.run(seconds: 3)
        XCTAssertGreaterThan(trace.final.underruns, 0)
        XCTAssertFalse(trace.final.playing)
        sim.starved = false
        trace = sim.run(seconds: 20, from: 0.1)
        XCTAssertTrue(trace.final.playing)
        XCTAssertLessThan(trace.peak, 10_000, "after an underrun")

        // Same-segment re-anchor beyond the jump threshold.
        var reanchored = second
        reanchored.anchorLocalNs += 20_000_000
        let jumps = trace.final.jumps
        sim.publish([reanchored])
        trace = sim.run(seconds: 20, from: 0.1)
        XCTAssertEqual(trace.final.jumps, jumps + 1)
        XCTAssertLessThan(trace.peak, 10_000, "after a jump")

        // A reset (output restarted, maybe on another device) clears it: the transient comes back.
        sc_renderer_reset_state(sim.renderer)
        sim.startNewSegment(id: 3, previous: reanchored)
        trace = sim.run(seconds: 20, from: 0.3)
        XCTAssertEqual(trace.final.segmentId, 3)
        XCTAssertGreaterThan(trace.peak, 100_000, "reset_state clears the integrator")
    }

    /// Anti-windup regression guard: without feed-forward, large device errors must still be learned
    /// (an integration gate below SERVO_MAX_INTEGRAL_TERM / KP would lock the integrator out).
    func testLargeDeviceSkewIsLearnedWithoutFeedForward() {
        for skew in [450e-6, -500e-6] {
            let sim = DriftSim(outRate: 48_000, streamRate: 48_000, deviceSkew: skew)
            sim.viaAUCallback = true
            sim.frozenSampleTime = true
            sim.publish([sim.segment(id: 1, start: 0)])
            sim.run(seconds: 90)
            let trace = sim.run(seconds: 10)
            XCTAssertLessThan(trace.peak, 10_000, "device \(skew * 1e6) ppm")
            XCTAssertEqual(trace.final.jumps, 0)
        }
    }

    // MARK: - Phase steps

    /// Acceptance: a 2-7.5 ms phase step (below the jump threshold) is slewed out without > 5 % overshoot.
    func testTrimStepsSettleWithoutOvershoot() {
        for stepMs in [2.0, 5.0, 7.5] {
            let sim = DriftSim(outRate: 48_000, streamRate: 48_000, deviceSkew: 80e-6)
            sim.publish([sim.segment(id: 1, start: 0)])
            sim.run(seconds: 10)
            sc_renderer_set_trim_ns(sim.renderer, Int64(stepMs * 1e6))  // plays later: error goes negative
            let trace = sim.run(seconds: 30, threshold: 50_000)
            let stepNs = stepMs * 1e6
            XCTAssertEqual(trace.maxNegative, -stepNs, accuracy: stepNs * 0.02, "\(stepMs) ms")
            XCTAssertLessThan(trace.maxPositive, 0.05 * stepNs, "\(stepMs) ms overshoot")
            XCTAssertLessThan(trace.lastAbove ?? 0, 25, "\(stepMs) ms settling")
            XCTAssertEqual(trace.final.jumps, 0, "\(stepMs) ms: slewed, not jumped")
            XCTAssertLessThan(sim.run(seconds: 10).peak, 20_000, "\(stepMs) ms settled")
        }
    }

    func testReanchorStepSettlesWithoutOvershoot() {
        let sim = DriftSim(outRate: 48_000, streamRate: 44_100, deviceSkew: -80e-6)
        sim.publish([sim.segment(id: 1, start: 0)])
        sim.run(seconds: 10)
        sim.publish([sim.segment(id: 1, start: 0, anchorNs: DriftSim.t0 - 4_000_000)])  // content 4 ms earlier
        let trace = sim.run(seconds: 30, threshold: 50_000)
        XCTAssertEqual(trace.maxPositive, 4_000_000, accuracy: 80_000)
        XCTAssertGreaterThan(trace.maxNegative, -0.05 * 4_000_000)
        XCTAssertLessThan(trace.lastAbove ?? 0, 25)
        XCTAssertEqual(trace.final.jumps, 0)
    }

    /// The device skips 256 frames (overload): a 5.3 ms phase step for the servo and a discontinuity
    /// for the rate estimator, which must keep its estimate.
    func testDeviceSkipIsSlewedOutAndKeepsTheRateEstimate() {
        let sim = DriftSim(outRate: 48_000, streamRate: 48_000, deviceSkew: 80e-6)
        sim.publish([sim.segment(id: 1, start: 0)])
        sim.run(seconds: 10)
        sim.timeShiftNs = Int64((256 * 1e9 / (48_000 * (1 + 80e-6))).rounded())
        let trace = sim.run(seconds: 30, threshold: 50_000)
        XCTAssertGreaterThan(trace.maxPositive, 5_000_000)
        XCTAssertGreaterThan(trace.maxNegative, -0.05 * 5_333_000)
        XCTAssertLessThan(trace.lastAbove ?? 0, 25)
        XCTAssertEqual(trace.final.jumps, 0)
        XCTAssertEqual(trace.final.correctionPpm, -80, accuracy: 1)
        XCTAssertLessThan(sim.run(seconds: 10).peak, 20_000)
    }
}
