import Foundation
import AVFoundation

/// Decodes one audio file to interleaved stereo Float32 at `AppConstants.fileStreamRate`.
/// Mono is duplicated to both channels; more than two channels are down-mixed (or, if the
/// converter can't down-mix the layout, the first two channels are used).
/// Damaged data is skipped (one input block at a time, up to `maxConsecutiveReadErrors` blocks in
/// a row); what happened is reported through `takeReadIssue()`.
/// Not thread-safe: use from one queue.
final class TrackDecoder {
    enum DecoderError: Error, CustomStringConvertible {
        case unsupportedFormat
        case converterUnavailable

        var description: String {
            switch self {
            case .unsupportedFormat: return "Unsupported audio format."
            case .converterUnavailable: return "Can't convert this file's audio format."
            }
        }
    }

    /// A problem `read` ran into. EOF is never one.
    enum ReadIssue: Equatable {
        /// Damaged data was skipped; decoding continued after it.
        case skippedDamagedAudio
        /// The rest of the track could not be decoded: the track ends early (isAtEnd).
        case unreadable
    }

    static let blockFrames: AVAudioFrameCount = 4096
    /// Consecutive failed input reads (each skipping one block) before the rest of the file is
    /// given up on.
    static let maxConsecutiveReadErrors = 16

    let url: URL
    /// Track length in seconds (file frames / file rate).
    let durationSec: Double
    /// True once every frame of the track has been returned by `read`.
    private(set) var isAtEnd = false
    /// Track position (s) of the next frame `read` returns.
    var positionSec: Double { seekBaseSec + Double(framesSinceSeek) / outputRate }

    private let file: AVAudioFile
    private let fileRate: Double
    private let outputRate = AppConstants.fileStreamRate
    private let inputBuffer: AVAudioPCMBuffer
    /// Converter output (non-interleaved, 1 or 2 channels) staged for `read`.
    private let stagingBuffer: AVAudioPCMBuffer
    private let stagingChannels: Int
    private var converter: AVAudioConverter
    private var stagedOffset = 0
    private var inputExhausted = false
    private var converterFinished = false
    private var seekBaseSec = 0.0
    private var framesSinceSeek: Int64 = 0
    private var consecutiveReadErrors = 0
    private var pendingIssue: ReadIssue?

    init(url: URL) throws {
        self.url = url
        file = try AVAudioFile(forReading: url)
        let inFormat = file.processingFormat
        fileRate = inFormat.sampleRate
        let inChannels = Int(inFormat.channelCount)
        guard inChannels > 0, fileRate > 0 else { throw DecoderError.unsupportedFormat }
        durationSec = Double(file.length) / fileRate

        // Mono stays mono through the converter and is duplicated when interleaving.
        stagingChannels = inChannels == 1 ? 1 : 2
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate,
                                            channels: AVAudioChannelCount(stagingChannels), interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: Self.blockFrames),
              let staging = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: Self.blockFrames)
        else { throw DecoderError.unsupportedFormat }
        inputBuffer = input
        stagingBuffer = staging

        if inChannels <= 2 {
            guard let c = Self.makeConverter(from: inFormat, to: outFormat, downmix: false) else {
                throw DecoderError.converterUnavailable
            }
            converter = c
        } else if Self.hasSpatialLayout(inFormat),
                  let c = Self.makeConverter(from: inFormat, to: outFormat, downmix: true) {
            converter = c
            // Down-mixing needs a usable channel layout (discrete/unknown channels down-mix to
            // silence, so those go straight to the channel map). Probe one block and fall back
            // to the first two channels if the converter rejects it.
            if !convertNextBlock() || (stagingBuffer.frameLength == 0 && file.length > 0) {
                guard let mapped = Self.makeConverter(from: inFormat, to: outFormat, downmix: false) else {
                    throw DecoderError.converterUnavailable
                }
                converter = mapped
            }
            seek(toSec: 0)
        } else if let mapped = Self.makeConverter(from: inFormat, to: outFormat, downmix: false) {
            converter = mapped
        } else {
            throw DecoderError.converterUnavailable
        }
    }

    /// Moves to `seconds` (clamped to the track) and discards converter state.
    func seek(toSec seconds: Double) {
        let wanted = seconds.isFinite ? max(0, seconds) : 0
        let frame = min(AVAudioFramePosition((wanted * fileRate).rounded()), file.length)
        file.framePosition = frame
        converter.reset()
        inputExhausted = false
        converterFinished = false
        stagingBuffer.frameLength = 0
        stagedOffset = 0
        isAtEnd = false
        seekBaseSec = Double(frame) / fileRate
        framesSinceSeek = 0
        consecutiveReadErrors = 0
    }

    /// The most serious problem `read` ran into since the last call (nil if none); clears it.
    func takeReadIssue() -> ReadIssue? {
        defer { pendingIssue = nil }
        return pendingIssue
    }

    /// Writes up to `maxFrames` interleaved stereo frames. Returns fewer only at the end of the
    /// track (then `isAtEnd` is true).
    func read(into destination: UnsafeMutablePointer<Float>, maxFrames: Int) -> Int {
        var written = 0
        var emptyConversions = 0
        while written < maxFrames {
            let staged = Int(stagingBuffer.frameLength) - stagedOffset
            if staged <= 0 {
                if converterFinished { break }
                _ = convertNextBlock()
                if stagingBuffer.frameLength == 0 {
                    // Guard against a converter that keeps reporting data without producing any.
                    emptyConversions += 1
                    if emptyConversions > 16 { converterFinished = true }
                }
                continue
            }
            emptyConversions = 0
            let n = min(staged, maxFrames - written)
            guard let channels = stagingBuffer.floatChannelData else {
                converterFinished = true
                break
            }
            let left = channels[0] + stagedOffset
            let right = channels[stagingChannels - 1] + stagedOffset
            let out = destination + 2 * written
            for i in 0..<n {
                out[2 * i] = left[i]
                out[2 * i + 1] = right[i]
            }
            stagedOffset += n
            written += n
        }
        framesSinceSeek += Int64(written)
        if converterFinished && Int(stagingBuffer.frameLength) - stagedOffset <= 0 {
            isAtEnd = true
        }
        return written
    }

    // MARK: Private

    private static func makeConverter(from inFormat: AVAudioFormat, to outFormat: AVAudioFormat,
                                      downmix: Bool) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return nil }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        if inFormat.channelCount > 2 {
            if downmix {
                converter.downmix = true
            } else {
                converter.channelMap = [0, 1]
            }
        }
        return converter
    }

    /// True when the format's channel layout names speaker positions (needed for a down-mix).
    private static func hasSpatialLayout(_ format: AVAudioFormat) -> Bool {
        guard let layout = format.channelLayout else { return false }
        let raw = layout.layout
        switch layout.layoutTag {
        case kAudioChannelLayoutTag_UseChannelBitmap:
            return raw.pointee.mChannelBitmap.rawValue != 0
        case kAudioChannelLayoutTag_UseChannelDescriptions:
            guard let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return false }
            let count = Int(raw.pointee.mNumberChannelDescriptions)
            let descriptions = (UnsafeRawPointer(raw) + offset).assumingMemoryBound(to: AudioChannelDescription.self)
            // Labels 1..<400 are speaker positions; 400+ are discrete channels, 0 unused.
            return (0..<count).contains { i in
                let label = descriptions[i].mChannelLabel
                return label > kAudioChannelLabel_Unused && label < kAudioChannelLabel_Discrete
            }
        default:
            let family = layout.layoutTag & 0xFFFF_0000
            return family != kAudioChannelLayoutTag_DiscreteInOrder && family != kAudioChannelLayoutTag_Unknown
        }
    }

    /// Fills the staging buffer with the next converted block. Returns false on a converter error
    /// (the track is then treated as ended and `.unreadable` reported).
    @discardableResult
    private func convertNextBlock() -> Bool {
        stagingBuffer.frameLength = 0
        stagedOffset = 0
        var error: NSError?
        let status = converter.convert(to: stagingBuffer, error: &error) { [self] requested, inputStatus in
            provideInput(requested: requested, status: inputStatus)
        }
        switch status {
        case .haveData:
            return true
        case .inputRanDry:
            // Only possible after .noDataNow, which we never return; be defensive.
            if inputExhausted { converterFinished = true }
            return true
        case .endOfStream:
            // The SRC tail has been flushed into this (possibly partial) block.
            converterFinished = true
            return true
        case .error:
            converterFinished = true
            note(.unreadable)
            return false
        @unknown default:
            converterFinished = true
            note(.unreadable)
            return false
        }
    }

    private func note(_ issue: ReadIssue) {
        if pendingIssue != .unreadable { pendingIssue = issue }
    }

    /// AVAudioConverter input block. Once the file is exhausted it must keep answering
    /// .endOfStream: the converter calls it again while flushing its resampler tail.
    private func provideInput(requested: AVAudioPacketCount,
                              status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        if inputExhausted {
            status.pointee = .endOfStream
            return nil
        }
        let count = min(max(requested, 1), inputBuffer.frameCapacity)
        while true {
            let position = file.framePosition
            do {
                try file.read(into: inputBuffer, frameCount: count)
                if consecutiveReadErrors > 0, inputBuffer.frameLength > 0 { note(.skippedDamagedAudio) }
                consecutiveReadErrors = 0
                break
            } catch {
                inputBuffer.frameLength = 0
                // AVAudioFile throws at the end of the file (an error without a code, or at length),
                // so only a coded error before the end is damaged data.
                let atEnd = position >= file.length || (error as NSError).code == 0
                if atEnd || consecutiveReadErrors >= Self.maxConsecutiveReadErrors {
                    // Skipped into (or gave up before) the end: the rest of the track was unreadable.
                    if consecutiveReadErrors > 0 { note(.unreadable) }
                    break
                }
                // Damaged data: skip one block and try again (decoding resumes at the next good packet).
                consecutiveReadErrors += 1
                file.framePosition = min(file.length, position + AVAudioFramePosition(inputBuffer.frameCapacity))
            }
        }
        if inputBuffer.frameLength == 0 {
            inputExhausted = true
            status.pointee = .endOfStream
            return nil
        }
        status.pointee = .haveData
        return inputBuffer
    }
}
