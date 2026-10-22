import XCTest
import Foundation
import SyncCore

/// Deterministic xorshift64 generator for reproducible test positions.
private struct ResamplerTestRNG {
    var state: UInt64

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}

final class ResamplerTests: XCTestCase {
    private let frames = 20_000

    private func makeResampler(_ inRate: Double, _ outRate: Double) -> OpaquePointer {
        guard let rs = sc_resampler_create(inRate, outRate) else { fatalError("resampler allocation failed") }
        return rs
    }

    /// Stereo interleaved: L = a*sin(w f), R = a*cos(w f), w = 2*pi*freq/rate.
    private func sineSource(freq: Double, rate: Double, amplitude: Double = 0.9) -> [Float] {
        let w = 2 * Double.pi * freq / rate
        return (0..<frames).flatMap { f -> [Float] in
            [Float(amplitude * sin(w * Double(f))), Float(amplitude * cos(w * Double(f)))]
        }
    }

    private func interpolate(_ rs: OpaquePointer, _ src: [Float], _ pos: Double) -> (Float, Float) {
        var l: Float = 0, r: Float = 0
        src.withUnsafeBufferPointer { sc_resampler_interpolate(rs, $0.baseAddress, Int64(src.count / 2), pos, &l, &r) }
        return (l, r)
    }

    /// Error vs. the analytic sine at random fractional positions far from the edges, in dB.
    private func errorDB(inRate: Double, outRate: Double, freq: Double, seed: UInt64) -> Double {
        let rs = makeResampler(inRate, outRate)
        defer { sc_resampler_destroy(rs) }
        let src = sineSource(freq: freq, rate: inRate)
        let w = 2 * Double.pi * freq / inRate
        var rng = ResamplerTestRNG(state: seed)
        var errorPower = 0.0, signalPower = 0.0
        for _ in 0..<4_000 {
            let pos = 1_000 + rng.unit() * Double(frames - 2_000)
            let (l, r) = interpolate(rs, src, pos)
            let el = 0.9 * sin(w * pos), er = 0.9 * cos(w * pos)
            errorPower += pow(Double(l) - el, 2) + pow(Double(r) - er, 2)
            signalPower += el * el + er * er
        }
        return 10 * log10(errorPower / signalPower)
    }

    /// Output power gain (dB) of a sine resampled from inRate to outRate.
    private func gainDB(inRate: Double, outRate: Double, freq: Double) -> Double {
        let rs = makeResampler(inRate, outRate)
        defer { sc_resampler_destroy(rs) }
        let src = sineSource(freq: freq, rate: inRate, amplitude: 1)
        var power = 0.0, count = 0
        var pos = 1_000.0
        while pos < Double(frames - 1_000) {
            let (l, _) = interpolate(rs, src, pos)
            power += Double(l) * Double(l)
            count += 1
            pos += inRate / outRate
        }
        return 10 * log10(power / Double(count) / 0.5)
    }

    func testHalfTaps() {
        XCTAssertEqual(sc_resampler_half_taps(), 32)
    }

    func testOneKilohertzSineIsAccurate() {
        let db = errorDB(inRate: 44_100, outRate: 44_100, freq: 1_000, seed: 0x1234_5678)
        XCTAssertLessThanOrEqual(db, -80, "error \(db) dB")
    }

    func testTenKilohertzSineIsAccurate() {
        let db = errorDB(inRate: 44_100, outRate: 44_100, freq: 10_000, seed: 0xDEAD_BEEF)
        XCTAssertLessThanOrEqual(db, -60, "error \(db) dB")
    }

    func testDCGainIsOne() {
        let rs = makeResampler(44_100, 44_100)
        defer { sc_resampler_destroy(rs) }
        let src = [Float](repeating: 0.75, count: 2 * 400)
        var rng = ResamplerTestRNG(state: 42)
        for _ in 0..<5_000 {
            let (l, r) = interpolate(rs, src, 50 + rng.unit() * 300)
            XCTAssertEqual(l, 0.75, accuracy: 1e-5)
            XCTAssertEqual(r, 0.75, accuracy: 1e-5)
        }
    }

    func testSamplesOutsideTheSourceReadAsZero() {
        let rs = makeResampler(44_100, 44_100)
        defer { sc_resampler_destroy(rs) }
        let src = [Float](repeating: 1, count: 2 * 100)
        XCTAssertEqual(interpolate(rs, src, -40).0, 0)
        XCTAssertEqual(interpolate(rs, src, 140).1, 0)
        // Half a frame before the first sample, the symmetric kernel sees exactly half of a step.
        XCTAssertEqual(Double(interpolate(rs, src, -0.5).0), 0.5, accuracy: 0.01)
        XCTAssertEqual(Double(interpolate(rs, src, 50).0), 1, accuracy: 1e-5)
    }

    func testDownsamplingCutoff() {
        // 48k -> 44.1k: cutoff 0.96 * 22.05 kHz.
        let accurate = errorDB(inRate: 48_000, outRate: 44_100, freq: 1_000, seed: 7)
        XCTAssertLessThanOrEqual(accurate, -80, "1 kHz error \(accurate) dB")
        XCTAssertGreaterThan(gainDB(inRate: 48_000, outRate: 44_100, freq: 18_000), -0.5)
        XCTAssertLessThan(gainDB(inRate: 48_000, outRate: 44_100, freq: 23_500), -45, "aliasing tone not rejected")
        // Same tone at 48k -> 48k is in the transition band and mostly passes.
        XCTAssertGreaterThan(gainDB(inRate: 48_000, outRate: 48_000, freq: 21_000), -1)
        XCTAssertLessThan(gainDB(inRate: 48_000, outRate: 44_100, freq: 22_500), -20)
    }
}
