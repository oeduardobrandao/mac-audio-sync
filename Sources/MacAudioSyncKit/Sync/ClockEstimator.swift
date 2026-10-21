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

    /// Network round-trip excluding Host processing time.
    public var rttNs: Int64 { (t3 - t0) - (t2 - t1) }
    /// host - local, assuming symmetric paths.
    public var offsetNs: Double { (Double(t1 - t0) + Double(t2 - t3)) / 2 }
    /// Local time the offset measurement refers to.
    public var midLocalNs: Int64 { t0 + (t3 - t0) / 2 }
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

    public func hostNs(fromLocal local: Int64) -> Int64 {
        let d = Double(local - refLocalNs)
        return local + Int64((offsetNs + skew * d).rounded())
    }

    public func localNs(fromHost host: Int64) -> Int64 {
        // Solve host = local + offset + skew*(local - ref) for local, relative to ref for precision.
        let hostAtRef = Double(refLocalNs) + offsetNs
        let d = (Double(host) - hostAtRef) / (1 + skew)
        return refLocalNs + Int64(d.rounded())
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
///  - Converged when >= 12 samples have been accepted since reset and an estimate exists.
///  - A clock step (new low-RTT sample whose offset differs from the current estimate by more than
///    max(20 ms, 20 × jitter)) on 5 consecutive accepted samples resets the window to those samples.
public final class ClockEstimator {
    public let windowNs: Int64

    public init(windowNs: Int64 = 30_000_000_000) {
        self.windowNs = windowNs
    }

    public private(set) var estimate: ClockEstimate?

    public var isConverged: Bool {
        fatalError("unimplemented")
    }

    /// Adds a sample and returns the updated estimate (nil until enough data).
    @discardableResult
    public func add(_ sample: ClockSample) -> ClockEstimate? {
        fatalError("unimplemented")
    }

    public func reset() {
        fatalError("unimplemented")
    }
}
