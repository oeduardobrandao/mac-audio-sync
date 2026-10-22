import Accelerate
import Foundation

/// Result of comparing two virtual-output recordings.
public struct SyncAnalysis: Equatable, Sendable {
    /// Offset per analysed 2 s window, µs. Positive = "other" plays later than "reference".
    public var windowsUs: [Double]
    public var meanUs: Double
    public var maxAbsUs: Double
    /// Normalized cross-correlation peak (0...1) of the best window.
    public var correlation: Double

    public init(windowsUs: [Double], meanUs: Double, maxAbsUs: Double, correlation: Double) {
        self.windowsUs = windowsUs; self.meanUs = meanUs; self.maxAbsUs = maxAbsUs; self.correlation = correlation
    }
}

extension SyncAnalysis: CustomStringConvertible {
    public var description: String {
        let sorted = windowsUs.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let spread = sorted.isEmpty ? 0 : sorted[sorted.count - 1] - sorted[0]
        var lines = [
            "windows:     \(windowsUs.count) × \(Int(SyncAnalyzer.windowSec)) s",
            String(format: "mean offset: %+.1f µs  (positive = other plays later)", meanUs),
            String(format: "median:      %+.1f µs", median),
            String(format: "max |off|:   %.1f µs", maxAbsUs),
            String(format: "spread:      %.1f µs (max - min)", spread),
            String(format: "correlation: %.4f", correlation),
        ]
        let perWindow = windowsUs.map { String(format: "%+.1f", $0) }
        for start in stride(from: 0, to: perWindow.count, by: 10) {
            let row = perWindow[start..<min(start + 10, perWindow.count)].joined(separator: " ")
            lines.append((start == 0 ? "per window:  " : "             ") + row)
        }
        return lines.joined(separator: "\n")
    }
}

public enum SyncAnalyzerError: Error, CustomStringConvertible, LocalizedError {
    case unreadableFile(URL, String)
    case unsupportedFormat(URL, String)
    case missingSidecar(URL)
    case invalidSidecar(URL, String)
    case sampleRateMismatch(String)
    case noOverlap(String)
    case noSignal(String)

    public var description: String {
        switch self {
        case .unreadableFile(let url, let why): return "Cannot read \(url.path): \(why)"
        case .unsupportedFormat(let url, let why): return "Unsupported WAV \(url.lastPathComponent): \(why)"
        case .missingSidecar(let url): return "Missing sidecar \(url.path) (written by the virtual output on stop)"
        case .invalidSidecar(let url, let why): return "Invalid sidecar \(url.lastPathComponent): \(why)"
        case .sampleRateMismatch(let why): return "Sample rate mismatch: \(why)"
        case .noOverlap(let why): return "Recordings do not overlap enough: \(why)"
        case .noSignal(let which): return "Every window is silent (below -50 dBFS) in \(which); nothing to compare"
        }
    }

    public var errorDescription: String? { description }
}

/// Measures how far apart two Macs play the same stream, from WAVs written by the virtual
/// output backend (`<wav>` + `<wav>.json` sidecar with the real-clock time of frame 0).
public enum SyncAnalyzer {
    static let windowSec = 2.0
    static let skipSec = 3.0
    static let maxLagSec = 0.050
    static let silenceRms: Float = 0.003_162_277_7 // -50 dBFS

    public static func analyze(reference: URL, other: URL) throws -> SyncAnalysis {
        let ref = try Recording(url: reference)
        let oth = try Recording(url: other)
        guard abs(ref.sampleRate - oth.sampleRate) < 0.5 else {
            throw SyncAnalyzerError.sampleRateMismatch("\(reference.lastPathComponent) is \(ref.sampleRate) Hz, "
                + "\(other.lastPathComponent) is \(oth.sampleRate) Hz")
        }
        let rate = ref.sampleRate
        let nsPerFrame = 1e9 / rate
        let window = Int((windowSec * rate).rounded())
        let maxLag = Int((maxLagSec * rate).rounded())

        // Overlap on the real clock, minus the settling period at the start.
        let refEndNs = Double(ref.startRealNs) + Double(ref.frameCount) * nsPerFrame
        let othEndNs = Double(oth.startRealNs) + Double(oth.frameCount) * nsPerFrame
        let overlapStartNs = Double(max(ref.startRealNs, oth.startRealNs)) + skipSec * 1e9
        let overlapEndNs = min(refEndNs, othEndNs)
        guard overlapEndNs - overlapStartNs >= windowSec * 1e9 else {
            let overlapSec = max(0, (min(refEndNs, othEndNs) - Double(max(ref.startRealNs, oth.startRealNs))) / 1e9)
            throw SyncAnalyzerError.noOverlap(String(format: "%.2f s in common, need %.0f s (first %.0f s are skipped)",
                                                     overlapSec, skipSec + windowSec, skipSec))
        }

        let startDiffNs = Double(oth.startRealNs - ref.startRealNs)
        var refWindow = [Float](repeating: 0, count: window)
        var othWindow = [Float](repeating: 0, count: window + 2 * maxLag)
        var corr = [Float](repeating: 0, count: 2 * maxLag + 1)

        var offsetsUs: [Double] = []
        var bestCorrelation = 0.0
        var silentReference = 0, silentOther = 0, windows = 0
        var refStart = Int(((overlapStartNs - Double(ref.startRealNs)) / nsPerFrame).rounded(.up))
        while Double(ref.startRealNs) + Double(refStart + window) * nsPerFrame <= overlapEndNs {
            defer { refStart += window }
            // First frame of `other` heard at (or just before) the reference window's start.
            let othAligned = Int((Double(refStart) - startDiffNs / nsPerFrame).rounded(.down))
            let othStart = othAligned - maxLag
            ref.readMono(from: refStart, count: window, into: &refWindow)
            oth.readMono(from: othStart, count: othWindow.count, into: &othWindow)
            windows += 1
            let referenceSilent = rms(refWindow) < silenceRms
            let otherSilent = rms(Array(othWindow[maxLag..<(maxLag + window)])) < silenceRms
            if referenceSilent { silentReference += 1 }
            if otherSilent { silentOther += 1 }
            guard !referenceSilent, !otherSilent else { continue }

            // corr[j] = Σ ref[n] · oth[n + j]: the lag j at which `other` matches the reference.
            vDSP_conv(othWindow, 1, refWindow, 1, &corr, 1, vDSP_Length(corr.count), vDSP_Length(window))
            var peak: Float = 0
            var peakIndex: vDSP_Length = 0
            vDSP_maxvi(corr, 1, &peak, &peakIndex, vDSP_Length(corr.count))
            let j = Int(peakIndex)
            guard peak > 0 else { continue }

            var fraction = 0.0
            if j > 0 && j < corr.count - 1 {
                let l = Double(corr[j - 1]), c = Double(corr[j]), r = Double(corr[j + 1])
                let denominator = l - 2 * c + r
                if denominator < 0 { fraction = max(-0.5, min(0.5, 0.5 * (l - r) / denominator)) }
            }

            // Reference frame refStart (real time refStart·T + startRef) matches other frame
            // othStart + j + fraction (real time (othStart + j + fraction)·T + startOther).
            let delayNs = startDiffNs + (Double(othStart - refStart) + Double(j) + fraction) * nsPerFrame
            offsetsUs.append(delayNs / 1000)

            let refEnergy = Double(sumOfSquares(refWindow, from: 0, count: window))
            let othEnergy = Double(sumOfSquares(othWindow, from: j, count: window))
            if refEnergy > 0 && othEnergy > 0 {
                bestCorrelation = max(bestCorrelation, Double(peak) / (refEnergy * othEnergy).squareRoot())
            }
        }

        guard !offsetsUs.isEmpty else {
            let which = silentReference == windows && silentOther == windows ? "both recordings"
                : silentReference == windows ? "the reference (\(reference.lastPathComponent))"
                : silentOther == windows ? "the other recording (\(other.lastPathComponent))"
                : "at least one recording at every point in time"
            throw SyncAnalyzerError.noSignal(which)
        }
        let mean = offsetsUs.reduce(0, +) / Double(offsetsUs.count)
        let maxAbs = offsetsUs.map(abs).max() ?? 0
        return SyncAnalysis(windowsUs: offsetsUs, meanUs: mean, maxAbsUs: maxAbs, correlation: min(1, bestCorrelation))
    }

    private static func rms(_ samples: [Float]) -> Float {
        var value: Float = 0
        vDSP_rmsqv(samples, 1, &value, vDSP_Length(samples.count))
        return value
    }

    private static func sumOfSquares(_ samples: [Float], from start: Int, count: Int) -> Float {
        var value: Float = 0
        samples.withUnsafeBufferPointer { buf in
            vDSP_svesq(buf.baseAddress! + start, 1, &value, vDSP_Length(count))
        }
        return value
    }
}

/// A PCM WAV (16-bit integer or 32-bit float) plus its virtual-output sidecar.
private struct Recording {
    let url: URL
    let sampleRate: Double
    let startRealNs: Int64
    let channels: Int
    let isFloat: Bool
    let frameCount: Int
    private let data: Data
    private let dataOffset: Int

    private struct Sidecar: Decodable {
        var startRealNs: Int64
        var sampleRate: Double
    }

    init(url: URL) throws {
        self.url = url
        let sidecarURL = URL(fileURLWithPath: url.path + ".json")
        guard FileManager.default.fileExists(atPath: sidecarURL.path) else {
            throw SyncAnalyzerError.missingSidecar(sidecarURL)
        }
        let sidecar: Sidecar
        do {
            sidecar = try JSONDecoder().decode(Sidecar.self, from: Data(contentsOf: sidecarURL))
        } catch {
            throw SyncAnalyzerError.invalidSidecar(sidecarURL, "\(error)")
        }

        do {
            data = try Data(contentsOf: url, options: .alwaysMapped)
        } catch {
            throw SyncAnalyzerError.unreadableFile(url, error.localizedDescription)
        }
        let header = try Self.parseHeader(data, url: url)
        guard abs(header.sampleRate - sidecar.sampleRate) < 0.5 else {
            throw SyncAnalyzerError.sampleRateMismatch("\(url.lastPathComponent) header says \(header.sampleRate) Hz, "
                + "its sidecar says \(sidecar.sampleRate) Hz")
        }
        sampleRate = sidecar.sampleRate
        startRealNs = sidecar.startRealNs
        channels = header.channels
        isFloat = header.isFloat
        dataOffset = header.dataOffset
        frameCount = header.dataBytes / (header.channels * (header.isFloat ? 4 : 2))
    }

    /// Mono (L+R)/2 of frames [start, start+count) into `out`; frames outside the file read as 0.
    func readMono(from start: Int, count: Int, into out: inout [Float]) {
        out.withUnsafeMutableBufferPointer { dst in
            vDSP_vclr(dst.baseAddress!, 1, vDSP_Length(count))
            let first = max(start, 0)
            let end = min(start + count, frameCount)
            guard end > first else { return }
            let n = vDSP_Length(end - first)
            let o = dst.baseAddress! + (first - start)
            let stride = vDSP_Stride(channels)
            let bytesPerFrame = channels * (isFloat ? 4 : 2)
            data.withUnsafeBytes { raw in
                let base = raw.baseAddress! + dataOffset + first * bytesPerFrame
                if isFloat {
                    let p = base.assumingMemoryBound(to: Float.self)
                    if channels >= 2 {
                        vDSP_vadd(p, stride, p + 1, stride, o, 1, n)
                        var half: Float = 0.5
                        vDSP_vsmul(o, 1, &half, o, 1, n)
                    } else {
                        o.update(from: p, count: Int(n))
                    }
                } else {
                    let p = base.assumingMemoryBound(to: Int16.self)
                    var scale: Float = 1.0 / 32768
                    if channels >= 2 {
                        vDSP_vflt16(p, stride, o, 1, n)
                        var r = [Float](repeating: 0, count: Int(n))
                        vDSP_vflt16(p + 1, stride, &r, 1, n)
                        vDSP_vadd(o, 1, r, 1, o, 1, n)
                        scale *= 0.5
                    } else {
                        vDSP_vflt16(p, 1, o, 1, n)
                    }
                    vDSP_vsmul(o, 1, &scale, o, 1, n)
                }
            }
        }
    }

    private struct Header {
        var sampleRate: Double
        var channels: Int
        var isFloat: Bool
        var dataOffset: Int
        var dataBytes: Int
    }

    private static func parseHeader(_ data: Data, url: URL) throws -> Header {
        func u32(_ at: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
        }
        func u16(_ at: Int) -> UInt16 {
            data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt16.self)) }
        }
        func tag(_ at: Int) -> String { String(decoding: data[(data.startIndex + at)..<(data.startIndex + at + 4)], as: UTF8.self) }

        guard data.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else {
            throw SyncAnalyzerError.unsupportedFormat(url, "not a RIFF/WAVE file")
        }
        var format: (code: UInt16, channels: Int, rate: Double, bits: Int)?
        var offset = 12
        while offset + 8 <= data.count {
            let id = tag(offset)
            let size = Int(u32(offset + 4))
            let body = offset + 8
            if id == "fmt " {
                guard size >= 16, body + 16 <= data.count else { throw SyncAnalyzerError.unsupportedFormat(url, "short fmt chunk") }
                var code = u16(body)
                if code == 0xFFFE, size >= 26, body + 26 <= data.count { code = u16(body + 24) } // WAVE_FORMAT_EXTENSIBLE
                format = (code, Int(u16(body + 2)), Double(u32(body + 4)), Int(u16(body + 14)))
            } else if id == "data" {
                guard let f = format else { throw SyncAnalyzerError.unsupportedFormat(url, "data before fmt chunk") }
                let isFloat: Bool
                switch (f.code, f.bits) {
                case (1, 16): isFloat = false
                case (3, 32): isFloat = true
                default: throw SyncAnalyzerError.unsupportedFormat(url, "format \(f.code) with \(f.bits) bits (need 16-bit PCM or 32-bit float)")
                }
                guard f.channels >= 1 else { throw SyncAnalyzerError.unsupportedFormat(url, "no channels") }
                // A writer that was killed may leave the size at 0 or 0xFFFFFFFF: use what is there.
                let available = data.count - body
                let bytes = (size == 0 || size > available) ? available : size
                return Header(sampleRate: f.rate, channels: f.channels, isFloat: isFloat, dataOffset: body, dataBytes: bytes)
            }
            offset = body + size + (size & 1)
        }
        throw SyncAnalyzerError.unsupportedFormat(url, format == nil ? "no fmt chunk" : "no data chunk")
    }
}
