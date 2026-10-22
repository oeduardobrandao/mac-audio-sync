import XCTest
@testable import MacAudioSyncKit

/// Deterministic PRNG (xorshift64) so the simulations are reproducible.
private struct XorShift64 {
    private var state: UInt64

    init(seed: UInt64) {
        // splitmix64 step: spreads small seeds over the whole state.
        var z = seed &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        state = (z ^ (z >> 31)) | 1
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    /// Uniform in [0, 1).
    mutating func uniform() -> Double {
        Double(next() >> 11) * 0x1p-53
    }

    mutating func exponential(mean: Double) -> Double {
        -mean * log(1 - uniform())
    }
}

/// A Speaker/Host pair. The Speaker's local clock is the reference; the Host clock reads
/// `local + offset + skew * (local - start) + step`. One-way delays are `base + Exp(jitterMean)`
/// per direction, and a fraction of exchanges get a large extra delay in one direction.
private struct LinkSimulator {
    static let startLocalNs: Int64 = 123_456_789_000_000
    static let periodNs: Int64 = 250_000_000

    var rng: XorShift64
    var offsetNs = 5e9
    var skew = 50e-6
    var stepNs = 0.0
    var baseDelayNs = 1e6
    var jitterMeanNs = 2e6
    var outlierProbability = 0.1
    let hostProcessingNs = 20_000.0

    init(seed: UInt64) {
        rng = XorShift64(seed: seed)
    }

    func trueHostNs(atLocal local: Double) -> Double {
        local + offsetNs + stepNs + skew * (local - Double(Self.startLocalNs))
    }

    mutating func sample(index: Int) -> ClockSample {
        let t0 = Self.startLocalNs + Int64(index) * Self.periodNs
        var up = baseDelayNs + rng.exponential(mean: jitterMeanNs)
        var down = baseDelayNs + rng.exponential(mean: jitterMeanNs)
        if rng.uniform() < outlierProbability {
            let extra = 20e6 + 60e6 * rng.uniform()
            if rng.uniform() < 0.5 { up += extra } else { down += extra }
        }
        let arrival = Double(t0) + up
        return ClockSample(
            t0: t0,
            t1: Int64(trueHostNs(atLocal: arrival).rounded()),
            t2: Int64(trueHostNs(atLocal: arrival + hostProcessingNs).rounded()),
            t3: t0 + Int64((up + hostProcessingNs + down).rounded())
        )
    }

    /// Estimated minus true Host time at `local`.
    func error(of estimate: ClockEstimate, atLocal local: Int64) -> Double {
        Double(estimate.hostNs(fromLocal: local)) - trueHostNs(atLocal: Double(local))
    }
}

/// A noise-free sample with the given offset (host - local) and RTT, no host processing time.
private func exactSample(t0: Int64, offsetNs: Int64, rttNs: Int64) -> ClockSample {
    let t1 = t0 + rttNs / 2 + offsetNs
    return ClockSample(t0: t0, t1: t1, t2: t1, t3: t0 + rttNs)
}

/// A sample whose one-way delays differ: its measured offset is off by (up - down) / 2.
private func asymmetricSample(t0: Int64, offsetNs: Int64, upNs: Int64, downNs: Int64) -> ClockSample {
    let t1 = t0 + upNs + offsetNs
    return ClockSample(t0: t0, t1: t1, t2: t1, t3: t0 + upNs + downNs)
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
}

final class ClockEstimatorTests: XCTestCase {
    private struct RunResult {
        var offsetErrorNs: Double
        var skewError: Double
        var stepResets: Int
        var converged: Bool
    }

    /// 200 samples at 250 ms; errors evaluated at the newest sample's midpoint.
    private func run(seed: UInt64, configure: (inout LinkSimulator) -> Void = { _ in }) -> RunResult {
        var sim = LinkSimulator(seed: seed)
        configure(&sim)
        let estimator = ClockEstimator()
        var last = sim.sample(index: 0)
        estimator.add(last)
        for i in 1..<200 {
            last = sim.sample(index: i)
            estimator.add(last)
        }
        guard let estimate = estimator.estimate else {
            return RunResult(offsetErrorNs: .infinity, skewError: .infinity, stepResets: 0, converged: false)
        }
        return RunResult(
            offsetErrorNs: abs(sim.error(of: estimate, atLocal: last.midLocalNs)),
            skewError: abs(estimate.skew - sim.skew),
            stepResets: estimator.stepResetCount,
            converged: estimator.isConverged
        )
    }

    // MARK: - Accuracy

    /// The specified Wi-Fi-like link: 1 ms + Exp(2 ms) per direction, 10 % outliers of +20–80 ms.
    /// The selection keeps ~30 samples whose offsets still carry ~0.4 ms of asymmetry noise, so a
    /// least-squares fit over a 30 s window has a skew standard error of ~7 ppm. Over 400 seeds:
    /// |offset error| p50 114 µs / max 538 µs, |skew error| p50 6.3 ppm / max 33 ppm. Per-seed
    /// bounds sit above those maxima; the typical accuracy is checked through the median.
    func testAccuracyOnJitteryLinkAcrossSeeds() {
        let results = (1...25).map { run(seed: UInt64($0)) }
        for (i, r) in results.enumerated() {
            XCTAssertTrue(r.converged, "seed \(i + 1)")
            XCTAssertEqual(r.stepResets, 0, "spurious clock-step reset, seed \(i + 1)")
            XCTAssertLessThan(r.offsetErrorNs, 600_000, "seed \(i + 1)")
            XCTAssertLessThan(r.skewError, 40e-6, "seed \(i + 1)")
        }
        XCTAssertLessThan(median(results.map(\.offsetErrorNs)), 200_000)
        XCTAssertLessThan(median(results.map(\.skewError)), 10e-6)
    }

    /// Same model with wired-Ethernet-like jitter (Exp(0.1 ms)): the tight bounds hold for every seed.
    func testAccuracyOnQuietLinkMeetsTightBounds() {
        for seed in UInt64(1)...25 {
            let r = run(seed: seed) { $0.jitterMeanNs = 0.1e6 }
            XCTAssertTrue(r.converged, "seed \(seed)")
            XCTAssertEqual(r.stepResets, 0, "seed \(seed)")
            XCTAssertLessThan(r.offsetErrorNs, 100_000, "seed \(seed)")
            XCTAssertLessThan(r.skewError, 3e-6, "seed \(seed)")
        }
    }

    func testExactLinearFitWithLargeTimestamps() throws {
        // Noise-free samples: ~11 days of uptime, offset ~1e14 ns, skew -73 ppm.
        let start: Int64 = 950_000_000_000_000
        let offset0: Int64 = 123_456_789_012_345
        let skew = -73e-6
        let estimator = ClockEstimator()
        for i in 0..<100 {
            let t0 = start + Int64(i) * 250_000_000
            // The offset a sample measures belongs to its midpoint, t0 + rtt / 2.
            let offset = offset0 + Int64((skew * Double(t0 + 500_000 - start)).rounded())
            estimator.add(exactSample(t0: t0, offsetNs: offset, rttNs: 1_000_000))
        }
        let estimate = try XCTUnwrap(estimator.estimate)
        XCTAssertEqual(estimate.skew, skew, accuracy: 1e-10)
        let local = start + 99 * 250_000_000 + 500_000
        let expectedHost = local + offset0 + Int64((skew * Double(local - start)).rounded())
        XCTAssertEqual(Double(estimate.hostNs(fromLocal: local)), Double(expectedHost), accuracy: 2)
        XCTAssertLessThan(estimate.jitterNs, 1)
        XCTAssertEqual(estimate.minRttNs, 1_000_000)
        XCTAssertEqual(estimate.localNs(fromHost: expectedHost), local, accuracy: 2)
    }

    // MARK: - Convergence, fallback, clamping

    /// Consistent, low-RTT samples at the 50 ms fast-poll cadence (12 samples span only 0.55 s):
    /// converged exactly on the 12th, and again after a reset.
    func testConvergesAfterTwelveSamples() {
        let estimator = ClockEstimator()
        XCTAssertNil(estimator.estimate)
        XCTAssertFalse(estimator.isConverged)
        func sample(_ i: Int) -> ClockSample {
            exactSample(t0: 1_000_000_000_000 + Int64(i) * 50_000_000,
                        offsetNs: 5_000_000_000 + (i % 2 == 0 ? 200_000 : -200_000), rttNs: 2_000_000 + Int64(i % 3) * 300_000)
        }
        for i in 0..<11 {
            XCTAssertNotNil(estimator.add(sample(i)))
            XCTAssertFalse(estimator.isConverged, "after \(i + 1) samples")
        }
        estimator.add(sample(11))
        XCTAssertTrue(estimator.isConverged)

        estimator.reset()
        XCTAssertNil(estimator.estimate)
        XCTAssertFalse(estimator.isConverged)
        for i in 12..<23 { estimator.add(sample(i)) }
        XCTAssertFalse(estimator.isConverged)
        estimator.add(sample(23))
        XCTAssertTrue(estimator.isConverged)
    }

    /// A downlink-only queueing episode at join (the Host's backlog burst, AP power save):
    /// +20–60 ms on the reply path for the first second biases every sample by -10…-30 ms, and the
    /// 12-sample rule used to start playback with that bias. The quality gate waits for clean data.
    func testAsymmetricEpisodeAtJoinDelaysConvergenceUntilTheEstimateIsGood() throws {
        var rng = XorShift64(seed: 42)
        let start: Int64 = 400_000_000_000_000
        let trueOffset: Int64 = 7_000_000_000
        let estimator = ClockEstimator()
        func add(_ i: Int, extraDownNs: Double) {
            let up = 1_000_000 + Int64(rng.exponential(mean: 300_000))
            let down = 1_000_000 + Int64(rng.exponential(mean: 300_000) + extraDownNs)
            estimator.add(asymmetricSample(t0: start + Int64(i) * 50_000_000, offsetNs: trueOffset, upNs: up, downNs: down))
        }
        for i in 0..<20 {
            add(i, extraDownNs: 20e6 + 40e6 * rng.uniform())
            XCTAssertFalse(estimator.isConverged, "converged during the episode, sample \(i)")
            if i == 11 {
                // What the old rule would have started playback with.
                let early = try XCTUnwrap(estimator.estimate)
                XCTAssertGreaterThan(abs(early.offsetNs - Double(trueOffset)), 5_000_000)
            }
        }
        var i = 20
        while !estimator.isConverged && i < 200 {
            add(i, extraDownNs: 0)
            i += 1
        }
        XCTAssertTrue(estimator.isConverged)
        XCTAssertLessThanOrEqual(i, 40, "took more than 1 s of clean samples")
        XCTAssertEqual(try XCTUnwrap(estimator.estimate).offsetNs, Double(trueOffset), accuracy: 1_000_000)
    }

    /// A steady extra delay on one path looks perfectly consistent (low jitter); only the long
    /// round trip gives it away. Below and above the step-detection threshold (20 ms of bias).
    func testLowVarianceAsymmetricEpisodeIsNotTrusted() throws {
        for extraDown: Int64 in [30_000_000, 44_000_000] {
            let start: Int64 = 400_000_000_000_000
            let trueOffset: Int64 = -3_000_000_000
            let estimator = ClockEstimator()
            var i = 0
            for _ in 0..<40 { // 2 s
                let noise = Int64(i % 5) * 100_000
                estimator.add(asymmetricSample(t0: start + Int64(i) * 50_000_000, offsetNs: trueOffset,
                                               upNs: 1_000_000 + noise, downNs: 1_000_000 + extraDown + noise))
                i += 1
                XCTAssertFalse(estimator.isConverged, "extra \(extraDown): converged on biased data, sample \(i)")
            }
            XCTAssertLessThan(try XCTUnwrap(estimator.estimate).jitterNs, 1_000_000, "the bias is invisible in the jitter")
            while !estimator.isConverged && i < 200 {
                estimator.add(exactSample(t0: start + Int64(i) * 50_000_000, offsetNs: trueOffset, rttNs: 2_000_000 + Int64(i % 5) * 100_000))
                i += 1
            }
            XCTAssertTrue(estimator.isConverged, "extra \(extraDown)")
            XCTAssertEqual(try XCTUnwrap(estimator.estimate).offsetNs, Double(trueOffset), accuracy: 1_000_000, "extra \(extraDown)")
        }
    }

    /// Samples that never agree within 1 ms still converge once they span 3 s (60 samples at 50 ms),
    /// so a genuinely noisy link can't keep the Speaker silent.
    func testNoisyLinkConvergesAfterThreeSeconds() throws {
        let estimator = ClockEstimator()
        let start: Int64 = 2_000_000_000_000
        for i in 0..<61 {
            estimator.add(exactSample(t0: start + Int64(i) * 50_000_000,
                                      offsetNs: i % 2 == 0 ? 3_000_000 : -3_000_000, rttNs: 2_000_000))
            XCTAssertEqual(estimator.isConverged, i >= 60, "sample \(i)")
        }
        XCTAssertGreaterThan(try XCTUnwrap(estimator.estimate).jitterNs, 1_000_000)
    }

    /// Once converged, later bad data (high jitter, long round trips) never un-converges: the
    /// Speaker would fall silent.
    func testConvergenceLatchesUntilReset() {
        let estimator = ClockEstimator()
        let start: Int64 = 2_000_000_000_000
        var i: Int64 = 0
        for _ in 0..<12 {
            estimator.add(exactSample(t0: start + i * 50_000_000, offsetNs: 0, rttNs: 1_000_000))
            i += 1
        }
        XCTAssertTrue(estimator.isConverged)
        for _ in 0..<200 { // 50 s: the clean samples leave the 30 s window
            estimator.add(exactSample(t0: start + i * 250_000_000, offsetNs: i % 2 == 0 ? 8_000_000 : -8_000_000, rttNs: 60_000_000))
            i += 1
            XCTAssertTrue(estimator.isConverged)
        }
        XCTAssertGreaterThan(estimator.estimate?.jitterNs ?? 0, 1_000_000)
        estimator.reset()
        XCTAssertFalse(estimator.isConverged)
    }

    func testMedianOfAllSamplesWhileFewerThanEight() throws {
        let estimator = ClockEstimator()
        let offsets: [Int64] = [40_000, -10_000, 25_000, 90_000, 5_000, 30_000, -2_000]
        for (i, offset) in offsets.enumerated() {
            let estimate = try XCTUnwrap(estimator.add(
                exactSample(t0: 1_000_000_000_000 + Int64(i) * 250_000_000, offsetNs: offset, rttNs: 2_000_000 + Int64(i) * 1000)))
            let expected = median(offsets.prefix(i + 1).map(Double.init))
            XCTAssertEqual(estimate.offsetNs, expected, accuracy: 0.5, "after \(i + 1) samples")
            XCTAssertEqual(estimate.skew, 0)
            XCTAssertEqual(estimate.sampleCount, i + 1)
        }
    }

    func testMedianFallbackUntilThreeSecondSpan() throws {
        var sim = LinkSimulator(seed: 11)
        let estimator = ClockEstimator()
        let first = sim.sample(index: 0)
        estimator.add(first)
        var fitted = false
        for i in 1..<60 {
            let s = sim.sample(index: i)
            let estimate = try XCTUnwrap(estimator.add(s))
            if s.midLocalNs - first.midLocalNs < 3_000_000_000 {
                XCTAssertEqual(estimate.skew, 0, "sample \(i): span < 3 s must use the median")
            } else if estimate.skew != 0 {
                fitted = true
            }
        }
        XCTAssertTrue(fitted, "the least-squares fit never kicked in")
    }

    func testImplausibleSkewFallsBackToMedian() throws {
        let estimator = ClockEstimator()
        let start: Int64 = 10_000_000_000_000
        var offsets: [Double] = []
        for i in 0..<40 {
            let t0 = start + Int64(i) * 250_000_000
            let offset = 1_000_000 + Int64(1e-3 * Double(t0 - start)) // 1000 ppm: beyond the clamp
            offsets.append(Double(offset))
            estimator.add(exactSample(t0: t0, offsetNs: offset, rttNs: 1_000_000))
        }
        let estimate = try XCTUnwrap(estimator.estimate)
        XCTAssertEqual(estimate.skew, 0)
        XCTAssertEqual(estimate.offsetNs, median(offsets), accuracy: 0.5)
    }

    func testJitterIsRmsResidualAroundTheFit() throws {
        let estimator = ClockEstimator()
        for i in 0..<40 {
            let noise: Int64 = i % 2 == 0 ? 100_000 : -100_000
            estimator.add(exactSample(t0: 5_000_000_000_000 + Int64(i) * 250_000_000, offsetNs: 7_000_000 + noise, rttNs: 1_000_000))
        }
        let estimate = try XCTUnwrap(estimator.estimate)
        XCTAssertEqual(estimate.jitterNs, 100_000, accuracy: 1_000)
        XCTAssertEqual(estimate.offsetNs, 7_000_000, accuracy: 10_000)
        XCTAssertEqual(estimate.sampleCount, 40) // equal RTTs: everything is within the threshold
    }

    // MARK: - Window and selection

    func testWindowKeepsThirtySecondsAndAtMost400Samples() {
        let slow = ClockEstimator()
        for i in 0..<200 {
            slow.add(exactSample(t0: 1_000_000_000_000 + Int64(i) * 250_000_000, offsetNs: 0, rttNs: 1_000_000))
        }
        XCTAssertEqual(slow.windowCount, 121) // newest - 30 s ... newest, inclusive

        let fast = ClockEstimator()
        for i in 0..<500 {
            fast.add(exactSample(t0: 1_000_000_000_000 + Int64(i) * 10_000_000, offsetNs: 0, rttNs: 1_000_000))
        }
        XCTAssertEqual(fast.windowCount, 400)
    }

    func testHighRttSamplesAreNotSelected() throws {
        // 30 good samples (RTT 1 ms, offset 0) + 10 slow ones (RTT 40 ms, offset +15 ms).
        let estimator = ClockEstimator()
        for i in 0..<40 {
            let slow = i % 4 == 3
            estimator.add(exactSample(t0: 2_000_000_000_000 + Int64(i) * 250_000_000,
                                      offsetNs: slow ? 15_000_000 : 0, rttNs: slow ? 40_000_000 : 1_000_000))
        }
        let estimate = try XCTUnwrap(estimator.estimate)
        XCTAssertEqual(estimate.offsetNs, 0, accuracy: 1)
        XCTAssertEqual(estimate.sampleCount, 30)
    }

    // MARK: - Rejection

    func testGarbageSamplesAreRejected() throws {
        let estimator = ClockEstimator()
        let start: Int64 = LinkSimulator.startLocalNs
        func good(_ i: Int) -> ClockSample {
            exactSample(t0: start + Int64(i) * 50_000_000, offsetNs: 5_000_000_000 + Int64(i % 3) * 100_000, rttNs: 2_000_000)
        }
        for i in 0..<11 { estimator.add(good(i)) }
        let before = try XCTUnwrap(estimator.estimate)
        let t0: Int64 = start + 20 * 50_000_000
        let host = t0 + 5_000_000_000
        let garbage = [
            ClockSample(t0: t0, t1: host, t2: host + 2_000_000, t3: t0 + 1_000_000),   // negative RTT
            ClockSample(t0: t0, t1: host, t2: host + 1_000_000, t3: t0 + 1_000_000),   // zero RTT
            ClockSample(t0: t0, t1: host, t2: host, t3: t0 + 300_000_000),             // RTT > 250 ms
            ClockSample(t0: t0, t1: host, t2: host, t3: t0 - 1_000_000),               // t3 < t0
            ClockSample(t0: t0, t1: host + 1_000, t2: host, t3: t0 + 1_000_000),       // t2 < t1
            ClockSample(t0: t0, t1: .min, t2: .max, t3: t0 + 1_000_000),               // overflow
            ClockSample(t0: t0, t1: .min, t2: .min + 10, t3: t0 + 1_000_000),          // overflow
            ClockSample(t0: t0, t1: -1_000, t2: -1_000, t3: t0 + 1_000_000),           // negative Host time
            ClockSample(t0: t0, t1: (1 << 62) + 1, t2: (1 << 62) + 1, t3: t0 + 1_000_000), // beyond 2^62
        ]
        for sample in garbage {
            XCTAssertEqual(estimator.add(sample), before)
        }
        XCTAssertEqual(estimator.acceptedSinceReset, 11)
        XCTAssertFalse(estimator.isConverged)
        estimator.add(good(11))
        XCTAssertTrue(estimator.isConverged)
    }

    /// A hostile Host answering with t1/t2 near the Int64 limits (offset ~±9.22e18) used to be
    /// accepted, and the Speaker trapped in hostNs(fromLocal:) on its next status tick.
    func testForgedExtremeHostTimestampsNeverProduceAnEstimate() {
        let estimator = ClockEstimator()
        let t0: Int64 = 463_762_200_653_083
        for i in 0..<20 {
            let local = t0 + Int64(i) * 50_000_000
            let high = Int64.max - 100_000_000
            let low = local + (Int64.min + 2_000_000_000_000_000)
            XCTAssertNil(estimator.add(ClockSample(t0: local, t1: high, t2: high + 1_000, t3: local + 2_000_000)))
            XCTAssertNil(estimator.add(ClockSample(t0: local, t1: low, t2: low + 1_000, t3: local + 2_000_000)))
        }
        XCTAssertNil(estimator.estimate)
        XCTAssertFalse(estimator.isConverged)
        XCTAssertEqual(estimator.acceptedSinceReset, 0)
    }

    /// The largest accepted Host time (2^62): the model and both conversions stay representable.
    func testHostTimesAtTheBoundAreAcceptedAndConvertible() throws {
        let estimator = ClockEstimator()
        let start: Int64 = 1_000_000_000_000_000
        for i in 0..<12 { // constant offset; the newest sample's Host times are exactly 2^62
            let t0 = start + Int64(i) * 50_000_000
            let host: Int64 = (1 << 62) - Int64(11 - i) * 50_000_000
            estimator.add(ClockSample(t0: t0, t1: host, t2: host, t3: t0 + 2_000_000))
        }
        XCTAssertTrue(estimator.isConverged)
        let estimate = try XCTUnwrap(estimator.estimate)
        XCTAssertLessThanOrEqual(abs(estimate.offsetNs), Double(1 << 62))
        let local = start + 11 * 50_000_000 + 1_000_000
        XCTAssertEqual(Double(estimate.hostNs(fromLocal: local)), 0x1p62, accuracy: 1e6)
        XCTAssertEqual(Double(estimate.localNs(fromHost: 1 << 62)), Double(local), accuracy: 1e6)
        _ = estimate.localNs(fromHost: 0)
        _ = estimate.hostNs(fromLocal: .max)
        _ = estimate.hostNs(fromLocal: .min)
    }

    // MARK: - Conversions

    /// The finding's trap repros, extreme inputs and degenerate parameters: saturate, never trap.
    func testConversionsSaturateInsteadOfTrapping() {
        // Values from the verified crash (lldb): offset 9.2229e18 at local 463762200653083.
        let local: Int64 = 463_762_200_653_083
        let forgedHigh = ClockEstimate(offsetNs: 9.2229082746772705e18, skew: 0, refLocalNs: local - 1_000_000_000,
                                       minRttNs: 1e6, jitterNs: 0, sampleCount: 5)
        XCTAssertEqual(forgedHigh.hostNs(fromLocal: local), .max)
        let forgedLow = ClockEstimate(offsetNs: -9.221372036854841e18, skew: 0, refLocalNs: local,
                                      minRttNs: 1e6, jitterNs: 0, sampleCount: 12)
        XCTAssertEqual(forgedLow.localNs(fromHost: 1 << 62), .max)
        XCTAssertEqual(forgedLow.hostNs(fromLocal: .min), .min)

        let identity = ClockEstimate.identity
        for value: Int64 in [.min, .min + 1, -1, 0, 1, .max - 1, .max] {
            XCTAssertEqual(identity.hostNs(fromLocal: value), value)
        }
        for value: Int64 in [-(1 << 53), -1, 0, 1, 1 << 53] { // localNs goes through Double
            XCTAssertEqual(identity.localNs(fromHost: value), value)
        }
        XCTAssertEqual(identity.localNs(fromHost: .max), .max)
        XCTAssertEqual(identity.localNs(fromHost: .min), .min)
        let fast = ClockEstimate(offsetNs: 1e9, skew: 500e-6, refLocalNs: 0, minRttNs: 0, jitterNs: 0, sampleCount: 0)
        XCTAssertEqual(fast.hostNs(fromLocal: .max), .max)
        XCTAssertEqual(fast.hostNs(fromLocal: .min), .min)
        let slow = ClockEstimate(offsetNs: 1e9, skew: -500e-6, refLocalNs: 0, minRttNs: 0, jitterNs: 0, sampleCount: 0)
        XCTAssertEqual(slow.localNs(fromHost: .max), .max)
        XCTAssertEqual(slow.localNs(fromHost: .min), .min)

        let infinite = ClockEstimate(offsetNs: .infinity, skew: 0, refLocalNs: 0, minRttNs: 0, jitterNs: 0, sampleCount: 0)
        XCTAssertEqual(infinite.hostNs(fromLocal: 0), .max)
        XCTAssertEqual(infinite.localNs(fromHost: 0), .min)
        let nan = ClockEstimate(offsetNs: .nan, skew: .nan, refLocalNs: 5, minRttNs: 0, jitterNs: 0, sampleCount: 0)
        XCTAssertEqual(nan.hostNs(fromLocal: 42), 42)
        XCTAssertEqual(nan.localNs(fromHost: 42), 5)
        let singular = ClockEstimate(offsetNs: 0, skew: -1, refLocalNs: 100, minRttNs: 0, jitterNs: 0, sampleCount: 0)
        XCTAssertEqual(singular.localNs(fromHost: 200), .max)
        XCTAssertEqual(singular.localNs(fromHost: 0), .min)
        XCTAssertEqual(singular.localNs(fromHost: 100), 100) // 0 / 0
    }

    /// ClockSample's convenience accessors take raw network values: no traps either.
    func testClockSampleAccessorsDoNotTrap() {
        let s = ClockSample(t0: .min, t1: .max, t2: .min, t3: .max)
        _ = s.rttNs
        _ = s.midLocalNs
        XCTAssertTrue(s.offsetNs.isFinite)
        let normal = ClockSample(t0: 1_000, t1: 5_000_600, t2: 5_000_700, t3: 2_300)
        XCTAssertEqual(normal.rttNs, 1_200)
        XCTAssertEqual(normal.offsetNs, (5_000_600 - 1_000 + 5_000_700 - 2_300) / 2)
        XCTAssertEqual(normal.midLocalNs, 1_650)
    }

    // MARK: - Clock steps

    func testClockStepReconvergesWithinTenSamples() throws {
        for seed in UInt64(1)...20 {
            for step in [50e6, -50e6] {
                var sim = LinkSimulator(seed: seed)
                let estimator = ClockEstimator()
                for i in 0..<120 { estimator.add(sim.sample(index: i)) }
                XCTAssertTrue(estimator.isConverged)
                XCTAssertEqual(estimator.stepResetCount, 0, "seed \(seed): false step before the step")

                sim.stepNs = step
                var firstGood: Int?
                for k in 1...60 {
                    let s = sim.sample(index: 119 + k)
                    let estimate = try XCTUnwrap(estimator.add(s))
                    XCTAssertTrue(estimator.isConverged, "a step must not drop convergence")
                    let error = abs(sim.error(of: estimate, atLocal: s.midLocalNs))
                    if error < 2_000_000 {
                        if firstGood == nil { firstGood = k }
                    } else {
                        firstGood = nil
                    }
                }
                let k = try XCTUnwrap(firstGood, "seed \(seed) step \(step): never re-converged")
                XCTAssertLessThanOrEqual(k, 10, "seed \(seed) step \(step)")
                XCTAssertEqual(estimator.stepResetCount, 1, "seed \(seed) step \(step)")
            }
        }
    }

    func testIsolatedDeviatingSamplesDoNotResetTheWindow() throws {
        let estimator = ClockEstimator()
        let start: Int64 = 3_000_000_000_000
        var i: Int64 = 0
        func add(offset: Int64) {
            estimator.add(exactSample(t0: start + i * 250_000_000, offsetNs: offset, rttNs: 1_000_000))
            i += 1
        }
        for _ in 0..<40 { add(offset: 0) }
        // Four deviating low-RTT samples, then a normal one: no step, and the outliers are dropped.
        for _ in 0..<4 { add(offset: 50_000_000) }
        add(offset: 0)
        XCTAssertEqual(estimator.stepResetCount, 0)
        XCTAssertEqual(try XCTUnwrap(estimator.estimate).offsetNs, 0, accuracy: 1)
        // Five inconsistent deviating samples (alternating ±50 ms) are no step either.
        for j in 0..<5 { add(offset: j % 2 == 0 ? 50_000_000 : -50_000_000) }
        XCTAssertEqual(estimator.stepResetCount, 0)
        // Five consistent ones are.
        for _ in 0..<5 { add(offset: 80_000_000) }
        XCTAssertEqual(estimator.stepResetCount, 1)
        XCTAssertEqual(try XCTUnwrap(estimator.estimate).offsetNs, 80_000_000, accuracy: 1)
        XCTAssertEqual(estimator.windowCount, 5)
    }
}
