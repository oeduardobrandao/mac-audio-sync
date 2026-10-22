import Foundation
import XCTest
@testable import MacAudioSyncKit

final class SyncAnalyzerTests: XCTestCase {
    private let rate = 48_000.0
    private var nsPerFrame: Double { 1e9 / rate }
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncAnalyzerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Offsets recovered from content

    func testIdenticalRecordingsHaveZeroOffset() throws {
        let signal = AnalyzerTestPinkNoise.stereo(seed: 1, frames: 10 * 48_000)
        let a = try write("a", signal, startRealNs: 1_000_000_000_000)
        let b = try write("b", signal, startRealNs: 1_000_000_000_000)
        let result = try SyncAnalyzer.analyze(reference: a, other: b)
        assertOffsets(result, expectedUs: 0)
    }

    /// "other" plays every sample 250 µs (12 frames) later.
    func testOtherLate250Microseconds() throws {
        let start: Int64 = 5_000_000_000_000
        let (a, b) = try pair(seed: 2, contentShift: -12, delayNs: 250_000, refStart: start)
        XCTAssertEqual(try sidecarStart(b), start, "content shift alone, same recording start")
        let result = try SyncAnalyzer.analyze(reference: a, other: b)
        assertOffsets(result, expectedUs: 250)
    }

    /// "other" plays 1.5 ms (72 frames) early.
    func testOtherEarly1500Microseconds() throws {
        let (a, b) = try pair(seed: 3, contentShift: 72, delayNs: -1_500_000, refStart: 7_000_000_000_000)
        let result = try SyncAnalyzer.analyze(reference: a, other: b)
        assertOffsets(result, expectedUs: -1500)
    }

    /// The recordings start 1.234 s apart (and at a sub-frame phase); the sidecars compensate,
    /// leaving a true offset of +37.123 µs.
    func testStartTimeDifferenceIsCompensatedBySidecars() throws {
        let (a, b) = try pair(seed: 4, contentShift: 59_250, delayNs: 37_123, refStart: 9_000_000_000_000,
                              refFrames: 12 * 48_000, otherFrames: 9 * 48_000)
        let result = try SyncAnalyzer.analyze(reference: a, other: b)
        assertOffsets(result, expectedUs: 37.123)
    }

    /// A delay that is not a whole number of frames in the content itself (band-limited clicks).
    func testFractionalFrameDelayInContent() throws {
        let delaySec = 333e-6 // 15.984 frames
        let a = try write("a", AnalyzerTestClicks.stereo(seed: 5, frames: 10 * 48_000, rate: rate, delaySec: 0), startRealNs: 0)
        let b = try write("b", AnalyzerTestClicks.stereo(seed: 5, frames: 10 * 48_000, rate: rate, delaySec: delaySec), startRealNs: 0)
        let result = try SyncAnalyzer.analyze(reference: a, other: b)
        assertOffsets(result, expectedUs: 333)
    }

    func testOffsetNearTheLagLimitIsFound() throws {
        // Within ±50 ms: still found.
        let (a, b) = try pair(seed: 6, contentShift: -2_352, delayNs: 49_000_000, refStart: 0)
        assertOffsets(try SyncAnalyzer.analyze(reference: a, other: b), expectedUs: 49_000)
    }

    // MARK: Silence

    func testSilentWindowsAreSkipped() throws {
        var signal = AnalyzerTestPinkNoise.stereo(seed: 7, frames: 13 * 48_000)
        // Silence the 2nd analysed window (seconds 5...7) in both.
        for i in (5 * 48_000)..<(7 * 48_000) { signal.left[i] = 0; signal.right[i] = 0 }
        let a = try write("a", signal, startRealNs: 0)
        let b = try write("b", signal, startRealNs: 0)
        let result = try SyncAnalyzer.analyze(reference: a, other: b)
        XCTAssertEqual(result.windowsUs.count, 4) // windows at 3, 7, 9, 11 s; the one at 5 s is silent
        assertOffsets(result, expectedUs: 0)
    }

    func testAllSilentThrows() throws {
        let silence = AnalyzerTestStereo(left: [Float](repeating: 0, count: 8 * 48_000), right: [Float](repeating: 0, count: 8 * 48_000))
        let a = try write("a", silence, startRealNs: 0)
        let b = try write("b", silence, startRealNs: 0)
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: b)) { error in
            guard case SyncAnalyzerError.noSignal = error else { return XCTFail("unexpected \(error)") }
            XCTAssertTrue("\(error)".contains("both recordings"), "\(error)")
        }
    }

    func testSilentOtherRecordingIsNamed() throws {
        let frames = 8 * 48_000
        let a = try write("a", AnalyzerTestPinkNoise.stereo(seed: 12, frames: frames), startRealNs: 0)
        let silence = AnalyzerTestStereo(left: [Float](repeating: 0, count: frames), right: [Float](repeating: 0, count: frames))
        let b = try write("muted", silence, startRealNs: 0)
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: b)) { error in
            guard case SyncAnalyzerError.noSignal = error else { return XCTFail("unexpected \(error)") }
            XCTAssertTrue("\(error)".contains("other recording (muted.wav)"), "\(error)")
        }
    }

    // MARK: Errors

    func testMissingSidecarThrows() throws {
        let signal = AnalyzerTestPinkNoise.stereo(seed: 8, frames: 6 * 48_000)
        let a = try write("a", signal, startRealNs: 0)
        let b = try write("b", signal, startRealNs: 0, sidecar: false)
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: b)) { error in
            guard case SyncAnalyzerError.missingSidecar = error else { return XCTFail("unexpected \(error)") }
            XCTAssertTrue("\(error)".contains("b.wav.json"))
        }
    }

    func testMismatchedRatesThrow() throws {
        let signal = AnalyzerTestPinkNoise.stereo(seed: 9, frames: 6 * 48_000)
        let a = try write("a", signal, startRealNs: 0)
        let b = try write("b", signal, startRealNs: 0, sampleRate: 44_100)
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: b)) { error in
            guard case SyncAnalyzerError.sampleRateMismatch = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testSidecarDisagreeingWithHeaderThrows() throws {
        let signal = AnalyzerTestPinkNoise.stereo(seed: 10, frames: 6 * 48_000)
        let a = try write("a", signal, startRealNs: 0, sidecarRate: 44_100)
        let b = try write("b", signal, startRealNs: 0)
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: b)) { error in
            guard case SyncAnalyzerError.sampleRateMismatch = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testNoOverlapThrows() throws {
        let signal = AnalyzerTestPinkNoise.stereo(seed: 11, frames: 8 * 48_000)
        let a = try write("a", signal, startRealNs: 0)
        let b = try write("b", signal, startRealNs: 6_000_000_000) // only 2 s in common, < 3 s skip + 2 s
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: b)) { error in
            guard case SyncAnalyzerError.noOverlap = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testNotAWavThrows() throws {
        let a = directory.appendingPathComponent("junk.wav")
        try Data("hello".utf8).write(to: a)
        try Data(#"{"startRealNs":0,"sampleRate":48000}"#.utf8).write(to: URL(fileURLWithPath: a.path + ".json"))
        XCTAssertThrowsError(try SyncAnalyzer.analyze(reference: a, other: a)) { error in
            guard case SyncAnalyzerError.unsupportedFormat = error else { return XCTFail("unexpected \(error)") }
        }
    }

    // MARK: Helpers

    private func assertOffsets(_ result: SyncAnalysis, expectedUs: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(result.windowsUs.isEmpty, file: file, line: line)
        for (i, w) in result.windowsUs.enumerated() {
            XCTAssertEqual(w, expectedUs, accuracy: 20, "window \(i)", file: file, line: line)
        }
        XCTAssertEqual(result.meanUs, expectedUs, accuracy: 20, file: file, line: line)
        XCTAssertEqual(result.maxAbsUs, result.windowsUs.map(abs).max() ?? -1, accuracy: 1e-9, file: file, line: line)
        XCTAssertGreaterThan(result.correlation, 0.9, file: file, line: line)
        XCTAssertLessThanOrEqual(result.correlation, 1.0, file: file, line: line)
    }

    /// Reference plays content s[i] at refStart + i·T. Other's file holds s[i + contentShift] and
    /// its sidecar start is chosen so that every sample is heard `delayNs` after the reference.
    private func pair(seed: UInt64, contentShift k: Int, delayNs: Int64, refStart: Int64,
                      refFrames: Int = 10 * 48_000, otherFrames: Int = 10 * 48_000) throws -> (URL, URL) {
        let margin = 200_000
        let total = margin + max(refFrames, otherFrames + k) + margin
        let s = AnalyzerTestPinkNoise.stereo(seed: seed, frames: total)
        func slice(_ from: Int, _ count: Int) -> AnalyzerTestStereo {
            AnalyzerTestStereo(left: Array(s.left[(margin + from)..<(margin + from + count)]),
                   right: Array(s.right[(margin + from)..<(margin + from + count)]))
        }
        let otherStart = refStart + Int64((Double(k) * nsPerFrame).rounded()) + delayNs
        let a = try write("ref", slice(0, refFrames), startRealNs: refStart)
        let b = try write("other", slice(k, otherFrames), startRealNs: otherStart)
        return (a, b)
    }

    private func sidecarStart(_ url: URL) throws -> Int64 {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: url.path + ".json"))) as? [String: Any]
        return (json?["startRealNs"] as? NSNumber)?.int64Value ?? -1
    }

    private func write(_ name: String, _ signal: AnalyzerTestStereo, startRealNs: Int64, sampleRate: Double = 48_000,
                       sidecar: Bool = true, sidecarRate: Double? = nil) throws -> URL {
        let url = directory.appendingPathComponent("\(name).wav")
        try AnalyzerTestWAV.write16BitStereo(signal, sampleRate: Int(sampleRate), to: url)
        if sidecar {
            let json = #"{"startRealNs":\#(startRealNs),"sampleRate":\#(Int(sidecarRate ?? sampleRate))}"#
            try Data(json.utf8).write(to: URL(fileURLWithPath: url.path + ".json"))
        }
        return url
    }
}

// MARK: - Synthetic signals

private struct AnalyzerTestStereo {
    var left: [Float]
    var right: [Float]
}

/// Deterministic xorshift64* generator.
private struct AnalyzerTestRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }

    /// Uniform in [-1, 1).
    mutating func nextSigned() -> Float { Float(Double(next() >> 11) / Double(1 << 53) * 2 - 1) }
    mutating func nextUnit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

/// Paul Kellet's economy pink-noise filter over white noise; independent L/R.
private enum AnalyzerTestPinkNoise {
    static func stereo(seed: UInt64, frames: Int) -> AnalyzerTestStereo {
        var rng = AnalyzerTestRNG(seed: seed)
        let left = channel(frames, &rng)
        return AnalyzerTestStereo(left: left, right: channel(frames, &rng))
    }

    private static func channel(_ frames: Int, _ rng: inout AnalyzerTestRNG) -> [Float] {
        var out = [Float](repeating: 0, count: frames)
        var b0: Float = 0, b1: Float = 0, b2: Float = 0
        for i in 0..<frames {
            let white = rng.nextSigned()
            b0 = 0.99765 * b0 + white * 0.0990460
            b1 = 0.96300 * b1 + white * 0.2965164
            b2 = 0.57000 * b2 + white * 1.0526913
            out[i] = (b0 + b1 + b2 + white * 0.1848) * 0.08
        }
        return out
    }
}

/// Gaussian-windowed 2 kHz clicks at irregular times, evaluated analytically so they can be
/// delayed by any fraction of a frame.
private enum AnalyzerTestClicks {
    static func stereo(seed: UInt64, frames: Int, rate: Double, delaySec: Double) -> AnalyzerTestStereo {
        var rng = AnalyzerTestRNG(seed: seed)
        var times: [Double] = []
        var t = 0.05
        while t < Double(frames) / rate {
            times.append(t)
            t += 0.15 + 0.2 * rng.nextUnit()
        }
        let sigma = 0.0002, frequency = 2_000.0, reach = Int(6 * sigma * rate)
        var out = [Float](repeating: 0, count: frames)
        for clickTime in times {
            let center = (clickTime + delaySec) * rate
            let first = max(0, Int(center) - reach), last = min(frames - 1, Int(center) + reach)
            guard first <= last else { continue }
            for i in first...last {
                let dt = (Double(i) - center) / rate
                out[i] += Float(0.5 * exp(-0.5 * (dt / sigma) * (dt / sigma)) * cos(2 * Double.pi * frequency * dt))
            }
        }
        return AnalyzerTestStereo(left: out, right: out)
    }
}

private enum AnalyzerTestWAV {
    static func write16BitStereo(_ signal: AnalyzerTestStereo, sampleRate: Int, to url: URL) throws {
        let frames = signal.left.count
        var data = Data(capacity: 44 + frames * 4)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + frames * 4))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(2)); append(UInt32(sampleRate)); append(UInt32(sampleRate * 4))
        append(UInt16(4)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(frames * 4))
        for i in 0..<frames {
            append(quantize(signal.left[i]))
            append(quantize(signal.right[i]))
        }
        try data.write(to: url)
    }

    private static func quantize(_ x: Float) -> Int16 {
        Int16(max(-32768, min(32767, (x * 32768).rounded())))
    }
}
