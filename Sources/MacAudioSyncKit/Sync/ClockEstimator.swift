import Foundation

/// One NTP-style exchange, all ns. t0/t3 on the Speaker's local clock, t1/t2 on the Host's.
public struct ClockSample: Equatable, Sendable {
    public var t0: Int64
    public var t1: Int64
    public var t2: Int64
    public var t3: Int64

    public init(t0: Int64, t1: Int64, t2: Int64, t3: Int64) {
        self.t0 = t0; self.t1 = t1; self.t2 = t2; self.t3 = t3
    }

    // t1/t2 come off the network, so these never trap: they wrap (Int64) or lose precision
    // (Double) on absurd inputs. ClockEstimator validates samples before using them.

    /// Network round-trip excluding Host processing time.
    public var rttNs: Int64 { (t3 &- t0) &- (t2 &- t1) }
    /// host - local, assuming symmetric paths.
    public var offsetNs: Double {
        (ClockEstimate.difference(t1, t0) + ClockEstimate.difference(t2, t3)) / 2
    }
    /// Local time the offset measurement refers to.
    public var midLocalNs: Int64 { t0 &+ (t3 &- t0) / 2 }
}

/// Linear model of the Host clock as seen from the Speaker:
///   hostNs = localNs + offsetNs + skew * (localNs - refLocalNs)
public struct ClockEstimate: Equatable, Sendable {
    public var offsetNs: Double
    public var skew: Double
    public var refLocalNs: Int64
    /// Smallest RTT among samples in the window.
    public var minRttNs: Double
    /// RMS residual of the fitted samples (estimate of offset noise).
    public var jitterNs: Double
    /// Samples used in the fit.
    public var sampleCount: Int

    public init(offsetNs: Double, skew: Double, refLocalNs: Int64, minRttNs: Double, jitterNs: Double, sampleCount: Int) {
        self.offsetNs = offsetNs; self.skew = skew; self.refLocalNs = refLocalNs
        self.minRttNs = minRttNs; self.jitterNs = jitterNs; self.sampleCount = sampleCount
    }

    /// The Host itself: identity mapping.
    public static let identity = ClockEstimate(offsetNs: 0, skew: 0, refLocalNs: 0, minRttNs: 0, jitterNs: 0, sampleCount: 0)

    // Both conversions are total: any input and any parameters (they derive from network samples,
    // and the struct is public) give a result saturated to the Int64 range instead of trapping.
    // Non-finite parameters (NaN, or skew == -1) degrade to a zero correction.

    public func hostNs(fromLocal local: Int64) -> Int64 {
        Self.adding(offsetNs + skew * Self.difference(local, refLocalNs), to: local)
    }

    public func localNs(fromHost host: Int64) -> Int64 {
        // Solve host = local + offset + skew*(local - ref) for local, relative to ref for precision.
        Self.adding((Self.difference(host, refLocalNs) - offsetNs) / (1 + skew), to: refLocalNs)
    }

    /// `a - b` as a Double: exact while |a - b| < 2^53, never traps.
    static func difference(_ a: Int64, _ b: Int64) -> Double {
        let (d, overflow) = a.subtractingReportingOverflow(b)
        return overflow ? Double(a) - Double(b) : Double(d)
    }

    /// `base + delta.rounded()` saturated to the Int64 range; a NaN delta leaves `base` unchanged.
    static func adding(_ delta: Double, to base: Int64) -> Int64 {
        guard !delta.isNaN else { return base }
        let rounded = delta.rounded()
        if abs(rounded) < 0x1p63 { // exactly representable as Int64
            let (sum, overflow) = base.addingReportingOverflow(Int64(rounded))
            return overflow ? (rounded > 0 ? .max : .min) : sum
        }
        // |delta| >= 2^63 or infinite: the sum is near a limit or beyond, so a Double sum decides.
        let sum = Double(base) + rounded
        if sum >= 0x1p63 { return .max }
        if sum <= -0x1p63 { return .min }
        return Int64(sum)
    }
}

/// Robust offset + skew estimator over a sliding window of clock samples.
/// Not thread-safe: use from a single queue.
///
/// Requirements (implemented by the Sync module):
///  - Reject samples with rtt <= 0, rtt > 250 ms, or t3 < t0.
///  - Keep samples within `windowNs` of the newest sample's midLocalNs (and at most 400).
///  - Select the best samples by RTT: those with rtt <= max(minRtt * 1.5, 25th percentile rtt),
///    plus always at least the 8 lowest-RTT samples.
///  - Fit offset vs midLocalNs by least squares (centered, refLocalNs = mean of selected midLocalNs)
///    when the selected samples span >= 3 s and number >= 8; otherwise skew = 0 and offset = median
///    of selected offsets. Clamp |skew| <= 500e-6 (anything beyond is treated as noise → skew 0).
///  - jitterNs = RMS residual of the selected samples around the fit.
///  - Converged once >= 12 samples have been accepted since reset, an estimate exists, and either
///    the estimate is trustworthy — jitter <= 1 ms and minRtt / 2 + jitter <= 4 ms (asymmetry can
///    hide up to rtt / 2 of error) — or the accepted samples span >= 3 s (a genuinely slow or noisy
///    link must not keep the Speaker silent). Convergence latches until `reset()`. Without the
///    quality condition, a sub-second asymmetric delay episode at join (e.g. downlink queueing)
///    started playback 10-60 ms off and then crossfade-jumped; in simulation, episodes up to 2.5 s
///    now start within ~1 ms (p95 < 0.7 ms) without a jump, while clean links still converge after
///    12 samples (~0.6 s at the 50 ms poll interval).
///  - A clock step (new low-RTT sample whose offset differs from the current estimate by more than
///    max(20 ms, 20 × jitter)) on 5 consecutive accepted samples resets the window to those samples.
///
/// Interpretation details:
///  - "Low-RTT" for step detection means rtt <= the step threshold itself: path asymmetry can move
///    a sample's offset by at most rtt / 2, so such a sample can only deviate by more than the
///    threshold if the clock really moved. Higher-RTT samples neither count towards nor break the
///    run of 5. Deviating samples are held back from the window until the step is confirmed; a
///    non-deviating low-RTT sample discards them. Detection starts once the window holds 8
///    samples; before that the median absorbs bad early samples.
///  - A step resets the window only; the convergence state (and the count and span of samples
///    accepted since `reset()`) is kept, so a converged estimator stays converged across a step.
///  - A fitted |skew| > 500e-6 falls back to the median estimate (skew 0).
///  - Samples with t2 < t1, with t1/t2 outside 0...2^62 (t1/t2 come off the network; same bound as
///    WireLimits.maxTimeNs), whose differences overflow Int64, or with |offset| > 2^62 are rejected
///    as well, so a hostile Host can't drive the model to values the conversions can't represent.
public final class ClockEstimator {
    public let windowNs: Int64

    public init(windowNs: Int64 = 30_000_000_000) {
        self.windowNs = windowNs
    }

    public private(set) var estimate: ClockEstimate?

    /// Latched: becomes true when the convergence gate first passes and stays true (also across
    /// clock steps) until `reset()`.
    public private(set) var isConverged = false

    /// Adds a sample and returns the updated estimate (nil until enough data).
    @discardableResult
    public func add(_ sample: ClockSample) -> ClockEstimate? {
        guard let entry = Entry(sample) else { return estimate }
        acceptedSinceReset += 1
        firstAcceptedMidLocalNs = min(firstAcceptedMidLocalNs ?? entry.midLocalNs, entry.midLocalNs)
        newestAcceptedMidLocalNs = max(newestAcceptedMidLocalNs ?? entry.midLocalNs, entry.midLocalNs)
        defer { updateConvergence() }
        if window.count < Self.minSelectedSamples {
            stepCandidates.removeAll()
        } else if let current = estimate, holdForStepDetection(entry, current: current) {
            return estimate
        }
        append(entry)
        refit()
        return estimate
    }

    public func reset() {
        window.removeAll()
        stepCandidates.removeAll()
        newestMidLocalNs = .min
        estimate = nil
        acceptedSinceReset = 0
        firstAcceptedMidLocalNs = nil
        newestAcceptedMidLocalNs = nil
        isConverged = false
    }

    // MARK: - Internal state (internal for tests)

    static let maxRttNs: Int64 = 250_000_000
    /// Host timestamps (the Host's local ns) must lie in 0...2^62 — the bound the wire protocol
    /// applies to every other Host time (WireLimits.maxTimeNs, e.g. segment anchors). 2^62 ns is
    /// ~146 years of uptime, so no real Host is rejected; offsets stay far from the Int64 limits.
    static let maxHostTimeNs: Int64 = 1 << 62
    static let maxWindowSamples = 400
    static let minSelectedSamples = 8
    static let minFitSpanNs: Int64 = 3_000_000_000
    /// A skew fit is attempted from this span on, and used early if its standard error is small.
    static let minEarlyFitSpanNs: Int64 = 1_000_000_000
    static let maxEarlySkewStdErr = 5e-6
    /// Time-stratified selection: bin width and how much worse than the core selection a bin's
    /// best sample may be.
    static let selectionBinNs: Int64 = 1_000_000_000
    static let augmentRttSlackNs = 1_000_000.0
    static let maxSkew = 500e-6
    static let convergenceSampleCount = 12
    /// Convergence quality gate (see the type's documentation).
    static let convergenceMaxJitterNs = 1_000_000.0
    static let convergenceMaxErrorBoundNs = 4_000_000.0
    static let convergenceMaxWaitNs: Int64 = 3_000_000_000
    static let stepConfirmationCount = 5
    static let minStepThresholdNs = 20_000_000.0
    static let stepJitterFactor = 20.0

    private(set) var acceptedSinceReset = 0
    /// midLocalNs range of the samples accepted since `reset()` (kept across clock steps).
    private var firstAcceptedMidLocalNs: Int64?
    private var newestAcceptedMidLocalNs: Int64?
    /// Number of times a detected clock step replaced the window.
    private(set) var stepResetCount = 0
    var windowCount: Int { window.count }

    private struct Entry {
        let rttNs: Int64
        let midLocalNs: Int64
        let offsetNs: Double

        /// nil for invalid samples. Computes with overflow checks: t1/t2 come off the network.
        init?(_ s: ClockSample) {
            let hostRange = 0...ClockEstimator.maxHostTimeNs
            guard hostRange.contains(s.t1), hostRange.contains(s.t2) else { return nil }
            let (clientSpan, o1) = s.t3.subtractingReportingOverflow(s.t0)
            let (hostSpan, o2) = s.t2.subtractingReportingOverflow(s.t1)
            let (forward, o3) = s.t1.subtractingReportingOverflow(s.t0)
            let (backward, o4) = s.t2.subtractingReportingOverflow(s.t3)
            guard !(o1 || o2 || o3 || o4), clientSpan >= 0, hostSpan >= 0 else { return nil }
            let rtt = clientSpan - hostSpan
            guard rtt > 0, rtt <= ClockEstimator.maxRttNs else { return nil }
            let offset = (Double(forward) + Double(backward)) / 2
            guard abs(offset) <= Double(ClockEstimator.maxHostTimeNs) else { return nil }
            rttNs = rtt
            midLocalNs = s.t0 + clientSpan / 2
            offsetNs = offset
        }
    }

    private var window: [Entry] = []
    private var stepCandidates: [Entry] = []
    private var newestMidLocalNs: Int64 = .min

    private func append(_ entry: Entry) {
        window.append(entry)
        newestMidLocalNs = max(newestMidLocalNs, entry.midLocalNs)
        let (cutoff, overflow) = newestMidLocalNs.subtractingReportingOverflow(windowNs)
        if !overflow {
            window.removeAll { $0.midLocalNs < cutoff }
        }
        if window.count > Self.maxWindowSamples {
            window.removeFirst(window.count - Self.maxWindowSamples)
        }
    }

    private func updateConvergence() {
        guard !isConverged, let estimate, acceptedSinceReset >= Self.convergenceSampleCount,
              let first = firstAcceptedMidLocalNs, let newest = newestAcceptedMidLocalNs else { return }
        // Path asymmetry biases a sample's offset by up to rtt / 2 without showing in the data, so
        // agreement alone is not enough: the best round trip must be short as well.
        let trustworthy = estimate.jitterNs <= Self.convergenceMaxJitterNs
            && estimate.minRttNs / 2 + estimate.jitterNs <= Self.convergenceMaxErrorBoundNs
        let (span, overflow) = newest.subtractingReportingOverflow(first)
        isConverged = trustworthy || overflow || span >= Self.convergenceMaxWaitNs
    }

    /// Returns true when `entry` was consumed by clock-step detection (held back, or used to
    /// replace the window) instead of being appended normally.
    private func holdForStepDetection(_ entry: Entry, current: ClockEstimate) -> Bool {
        let threshold = max(Self.minStepThresholdNs, Self.stepJitterFactor * current.jitterNs)
        guard Double(entry.rttNs) <= threshold else { return false }

        let predicted = current.offsetNs + current.skew * Double(entry.midLocalNs - current.refLocalNs)
        guard abs(entry.offsetNs - predicted) > threshold else {
            stepCandidates.removeAll()
            return false
        }
        // The candidates of one step must agree with each other; otherwise start a new run.
        if let first = stepCandidates.first, abs(entry.offsetNs - first.offsetNs) > threshold {
            stepCandidates.removeAll()
        }
        stepCandidates.append(entry)
        if stepCandidates.count >= Self.stepConfirmationCount {
            window = stepCandidates
            stepCandidates.removeAll()
            newestMidLocalNs = window.map(\.midLocalNs).max() ?? .min
            stepResetCount += 1
            refit()
        }
        return true
    }

    private func refit() {
        guard !window.isEmpty else {
            estimate = nil
            return
        }
        // Core selection, sorted by RTT: a prefix with rtt <= threshold, but at least 8 samples.
        let byRtt = window.sorted { $0.rttNs < $1.rttNs }
        let minRtt = byRtt[0].rttNs
        let rttThreshold = max(Double(minRtt) * 1.5, Self.percentile(byRtt.map { Double($0.rttNs) }, 0.25))
        let belowThreshold = byRtt.firstIndex { Double($0.rttNs) > rttThreshold } ?? byRtt.count
        var selected = Array(byRtt.prefix(max(belowThreshold, min(Self.minSelectedSamples, byRtt.count))))

        // Time stratification: the lowest-RTT samples can all come from one period (e.g. the fast
        // 50 ms polling burst at join, when the CPU is busy and round trips are shortest). Without
        // later samples the fit's time span can't grow, the estimate freezes and drifts away at the
        // clocks' relative skew. So every 1 s bin contributes its best sample if it is reasonable;
        // the RTT weights below keep such samples from dominating the fit.
        let augmentBound = max(3 * rttThreshold, rttThreshold + Self.augmentRttSlackNs)
        var bestPerBin: [Int64: Entry] = [:]
        for e in window {
            let bin = (newestMidLocalNs &- e.midLocalNs) / Self.selectionBinNs
            if let best = bestPerBin[bin], best.rttNs <= e.rttNs { continue }
            bestPerBin[bin] = e
        }
        var coveredBins = Set<Int64>()
        for e in selected { coveredBins.insert((newestMidLocalNs &- e.midLocalNs) / Self.selectionBinNs) }
        for (bin, e) in bestPerBin where !coveredBins.contains(bin) && Double(e.rttNs) <= augmentBound {
            selected.append(e)
        }

        let n = Double(selected.count)
        // Weights ∝ (minRtt/rtt)^2, normalized to mean 1: path asymmetry error scales with rtt.
        var weights = selected.map { pow(Double(minRtt) / Double($0.rttNs), 2) }
        let weightSum = weights.reduce(0, +)
        weights = weights.map { $0 * n / weightSum }

        // Center both axes (ns values are ~1e15; raw sums would lose precision in Double).
        let base = selected[0]
        var midSum: Int64 = 0
        var minMid = Int64.max
        var maxMid = Int64.min
        for e in selected {
            midSum += e.midLocalNs - base.midLocalNs
            minMid = min(minMid, e.midLocalNs)
            maxMid = max(maxMid, e.midLocalNs)
        }
        let refLocalNs = base.midLocalNs + Int64((Double(midSum) / n).rounded())
        let xs = selected.map { Double($0.midLocalNs - refLocalNs) }
        let ys = selected.map { $0.offsetNs - base.offsetNs }

        var intercept = Self.median(ys)
        var skew = 0.0
        let span = maxMid - minMid
        if span >= Self.minEarlyFitSpanNs && selected.count >= Self.minSelectedSamples {
            var xMean = 0.0
            var yMean = 0.0
            for i in xs.indices {
                xMean += weights[i] * xs[i]
                yMean += weights[i] * ys[i]
            }
            xMean /= n
            yMean /= n
            var sxx = 0.0
            var sxy = 0.0
            for i in xs.indices {
                sxx += weights[i] * (xs[i] - xMean) * (xs[i] - xMean)
                sxy += weights[i] * (xs[i] - xMean) * (ys[i] - yMean)
            }
            let slope = sxx > 0 ? sxy / sxx : .infinity
            if abs(slope) <= Self.maxSkew {
                let fitIntercept = yMean - slope * xMean
                // Before the full span, accept the slope only when it is statistically tight.
                var trusted = span >= Self.minFitSpanNs
                if !trusted && selected.count > 2 {
                    var rss = 0.0
                    for i in xs.indices {
                        let r = ys[i] - (fitIntercept + slope * xs[i])
                        rss += weights[i] * r * r
                    }
                    let slopeStdErr = (rss / (n - 2) / sxx).squareRoot()
                    trusted = slopeStdErr <= Self.maxEarlySkewStdErr
                }
                if trusted {
                    skew = slope
                    intercept = fitIntercept
                }
            }
        }

        var squaredResiduals = 0.0
        for i in xs.indices {
            let r = ys[i] - (intercept + skew * xs[i])
            squaredResiduals += weights[i] * r * r
        }
        estimate = ClockEstimate(
            offsetNs: base.offsetNs + intercept,
            skew: skew,
            refLocalNs: refLocalNs,
            minRttNs: Double(minRtt),
            jitterNs: (squaredResiduals / n).squareRoot(),
            sampleCount: selected.count
        )
    }

    /// Linear interpolation between closest ranks; `sorted` must be ascending and non-empty.
    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        let rank = p * Double(sorted.count - 1)
        let lower = Int(rank.rounded(.down))
        let upper = min(lower + 1, sorted.count - 1)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - Double(lower))
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}
