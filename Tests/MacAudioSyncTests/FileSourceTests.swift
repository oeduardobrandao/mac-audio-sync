import XCTest
import AVFoundation
import SyncCore
@testable import MacAudioSyncKit

final class FileSourceTests: XCTestCase {
    private var directory: URL!
    private let rate = AppConstants.fileStreamRate
    /// Duration of one 4096-frame production block.
    private let blockNs = Int64(4096 / AppConstants.fileStreamRate * 1e9) + 1

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileSourceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    /// Writes a Float32 WAV whose sample for (channel, frame) is `sample(channel, frame)`.
    @discardableResult
    private func writeWAV(_ name: String, sampleRate: Double, channels: Int, frames: Int,
                          layoutTag: AudioChannelLayoutTag? = nil,
                          sample: (Int, Int) -> Float) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        if let layoutTag {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = layoutTag
            settings[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        // The writer must be released (closing the file) before anyone reads it.
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                        frameCapacity: AVAudioFrameCount(max(frames, 1))))
            buffer.frameLength = AVAudioFrameCount(frames)
            let data = try XCTUnwrap(buffer.floatChannelData)
            for c in 0..<channels {
                for f in 0..<frames { data[c][f] = sample(c, f) }
            }
            try file.write(from: buffer)
        }
        return url
    }

    private func sine(_ frequency: Double, _ amplitude: Double, rate: Double) -> (Int, Int) -> Float {
        { _, f in Float(amplitude * sin(2 * .pi * frequency * Double(f) / rate)) }
    }

    /// Decodes everything left in `decoder` as interleaved stereo.
    private func decodeAll(_ decoder: TrackDecoder) -> [Float] {
        var out: [Float] = []
        var block = [Float](repeating: 0, count: 4096 * 2)
        while true {
            let n = block.withUnsafeMutableBufferPointer { decoder.read(into: $0.baseAddress!, maxFrames: 4096) }
            out.append(contentsOf: block[0..<(2 * n)])
            if n < 4096 {
                XCTAssertTrue(decoder.isAtEnd)
                break
            }
        }
        return out
    }

    private func positiveZeroCrossings(_ interleaved: [Float], channel: Int, frames: Range<Int>) -> Int {
        var count = 0
        for f in frames.dropFirst() where interleaved[2 * (f - 1) + channel] < 0 && interleaved[2 * f + channel] >= 0 {
            count += 1
        }
        return count
    }

    private func makeEngine() -> HostEngine {
        HostEngine(serviceName: "FileSourceTests", output: nil, tcpPort: 0)
    }

    private func readRing(_ engine: HostEngine, from start: Int64, frames: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        let got = out.withUnsafeMutableBufferPointer { sc_ring_read_f32(engine.ring.raw, start, $0.baseAddress, UInt32(frames)) }
        XCTAssertEqual(Int(got), frames, "ring range not available")
        return out
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// Transport and playlist calls run asynchronously on engine.queue while the source is active:
    /// waits until everything queued so far has run.
    private func settle(_ engine: HostEngine) {
        engine.queue.sync {}
    }

    /// Waits until the producer has finished the playlist (our segment closed after its last frame).
    private func waitForProductionEnd(_ engine: HostEngine, timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { engine.segments.last.map { $0.endFrame != nil } ?? false }
    }

    /// Sleeps until `hostNs` (HostClock).
    private func sleep(untilHostNs hostNs: Int64) {
        let remaining = hostNs - HostClock.nowNs()
        if remaining > 0 { Thread.sleep(forTimeInterval: Double(remaining) / 1e9) }
    }

    /// What NowPlaying shows at `hostNs` (title and position) from the published timeline.
    private func heard(_ engine: HostEngine, atHostNs hostNs: Int64) -> (title: String, positionSec: Double)? {
        guard let display = NowPlayingResolver.display(nowPlaying: engine.nowPlaying, segments: engine.segments,
                                                      hostNs: hostNs),
              let position = display.positionSec else { return nil }
        return (display.title, position)
    }

    // MARK: TrackDecoder

    func testDecoderResamplesMono48kToStereo44k() throws {
        let url = try writeWAV("mono48k.wav", sampleRate: 48_000, channels: 1, frames: 48_000,
                               sample: sine(1000, 0.5, rate: 48_000))
        let decoder = try TrackDecoder(url: url)
        XCTAssertEqual(decoder.durationSec, 1.0, accuracy: 1e-9)
        let out = decodeAll(decoder)
        let frames = out.count / 2
        XCTAssertEqual(frames, 44_100, accuracy: 16, "1 s at 48 kHz → ~44100 frames, tail flushed")
        XCTAssertEqual(decoder.positionSec, Double(frames) / rate, accuracy: 1e-9)

        for f in 0..<frames { XCTAssertEqual(out[2 * f], out[2 * f + 1], "mono duplicated to both channels") }

        // 1 kHz: ~900 positive-going crossings over 0.9 s.
        let crossings = positiveZeroCrossings(out, channel: 0, frames: 2205..<41_895)
        XCTAssertEqual(Double(crossings) / 0.9, 1000, accuracy: 3)

        // No converter latency: output frame n is the input signal at n / 44100 s.
        var maxError: Float = 0
        for f in 64..<(frames - 64) {
            let expected = Float(0.5 * sin(2 * .pi * 1000 * Double(f) / rate))
            maxError = max(maxError, abs(out[2 * f] - expected))
        }
        XCTAssertLessThan(maxError, 0.01)
        XCTAssertGreaterThan(abs(out[2 * 10]), 0.1, "start is not padded with silence")
    }

    func testDecoderPassesThrough44kStereoWithExactFrameCount() throws {
        let frames = 88_200
        let left = sine(440, 0.6, rate: rate)
        let right = sine(660, 0.3, rate: rate)
        let url = try writeWAV("stereo44k.wav", sampleRate: rate, channels: 2, frames: frames) { c, f in
            c == 0 ? left(0, f) : right(1, f)
        }
        let decoder = try TrackDecoder(url: url)
        XCTAssertEqual(decoder.durationSec, 2.0, accuracy: 1e-9)
        let out = decodeAll(decoder)
        XCTAssertEqual(out.count / 2, frames)
        XCTAssertEqual(decoder.positionSec, 2.0, accuracy: 1e-9)
        var maxError: Float = 0
        for f in 0..<frames {
            maxError = max(maxError, abs(out[2 * f] - left(0, f)), abs(out[2 * f + 1] - right(1, f)))
        }
        XCTAssertLessThan(maxError, 1e-6)
        // Reading at the end keeps returning nothing.
        var scratch = [Float](repeating: 0, count: 64)
        XCTAssertEqual(scratch.withUnsafeMutableBufferPointer { decoder.read(into: $0.baseAddress!, maxFrames: 32) }, 0)
    }

    func testDecoderSeekAndReuseAfterEnd() throws {
        let frames = 88_200
        let url = try writeWAV("ramp.wav", sampleRate: rate, channels: 2, frames: frames) { c, f in
            Float(f) / Float(frames) * (c == 0 ? 1 : -1)
        }
        let decoder = try TrackDecoder(url: url)
        decoder.seek(toSec: 1.5)
        XCTAssertEqual(decoder.positionSec, 1.5, accuracy: 1e-9)
        let tail = decodeAll(decoder)
        XCTAssertEqual(tail.count / 2, 22_050)
        XCTAssertEqual(tail[0], Float(66_150) / Float(frames), accuracy: 1e-6)
        XCTAssertEqual(tail[1], -Float(66_150) / Float(frames), accuracy: 1e-6)

        // Seeking after the end resets the converter.
        decoder.seek(toSec: 0.25)
        XCTAssertFalse(decoder.isAtEnd)
        let rest = decodeAll(decoder)
        XCTAssertEqual(rest.count / 2, frames - 11_025)
        XCTAssertEqual(rest[0], Float(11_025) / Float(frames), accuracy: 1e-6)

        // Out of range seeks clamp.
        decoder.seek(toSec: 99)
        XCTAssertEqual(decodeAll(decoder).count, 0)
        decoder.seek(toSec: -3)
        XCTAssertEqual(decoder.positionSec, 0)
    }

    func testDecoderSeekWithResampling() throws {
        let url = try writeWAV("mono48k-seek.wav", sampleRate: 48_000, channels: 1, frames: 48_000,
                               sample: sine(1000, 0.5, rate: 48_000))
        let decoder = try TrackDecoder(url: url)
        decoder.seek(toSec: 0.5)
        let out = decodeAll(decoder)
        XCTAssertEqual(out.count / 2, 22_050, accuracy: 16)
        var maxError: Float = 0
        for f in 64..<(out.count / 2 - 64) {
            let expected = Float(0.5 * sin(2 * .pi * 1000 * (0.5 + Double(f) / rate)))
            maxError = max(maxError, abs(out[2 * f] - expected))
        }
        XCTAssertLessThan(maxError, 0.01)
    }

    /// Quadraphonic CAF (layout preserved): AVAudioConverter down-mix, front-left → left.
    func testDecoderDownmixesSpatialMultichannel() throws {
        let url: URL
        do {
            url = try writeWAV("quad.caf", sampleRate: rate, channels: 4, frames: 44_100,
                               layoutTag: kAudioChannelLayoutTag_Quadraphonic) { c, f in
                c == 0 ? 0.5 * Float(sin(2 * .pi * 440 * Double(f) / 44_100)) : 0
            }
        } catch {
            throw XCTSkip("could not write a 4-channel CAF: \(error)")
        }
        let decoder = try TrackDecoder(url: url)
        let out = decodeAll(decoder)
        XCTAssertEqual(out.count / 2, 44_100)
        let leftPeak = stride(from: 0, to: out.count, by: 2).map { abs(out[$0]) }.max() ?? 0
        let rightPeak = stride(from: 1, to: out.count, by: 2).map { abs(out[$0]) }.max() ?? 0
        XCTAssertGreaterThan(leftPeak, 0.1, "front-left content reaches the left output")
        XCTAssertLessThan(rightPeak, 0.01)
        XCTAssertTrue(out.allSatisfy { $0.isFinite })
    }

    /// 4-channel WAV reads back as discrete channels (no positions): the first two are used.
    func testDecoderMapsDiscreteMultichannelToFirstTwo() throws {
        let url: URL
        do {
            url = try writeWAV("discrete.wav", sampleRate: rate, channels: 4, frames: 44_100,
                               layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4) { c, f in
                Float(c + 1) * 0.1 + Float(f % 7) * 0.001
            }
        } catch {
            throw XCTSkip("could not write a 4-channel WAV: \(error)")
        }
        let decoder = try TrackDecoder(url: url)
        let out = decodeAll(decoder)
        XCTAssertEqual(out.count / 2, 44_100)
        for f in stride(from: 0, to: 44_100, by: 997) {
            XCTAssertEqual(out[2 * f], 0.1 + Float(f % 7) * 0.001, accuracy: 1e-6)
            XCTAssertEqual(out[2 * f + 1], 0.2 + Float(f % 7) * 0.001, accuracy: 1e-6)
        }
    }

    func testDecoderRejectsUnreadableFile() throws {
        let url = directory.appendingPathComponent("garbage.wav")
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: url)
        XCTAssertThrowsError(try TrackDecoder(url: url))
    }

    /// Compressed input: AAC priming/remainder handled and the tail is not truncated.
    func testDecoderDecodesAACFileToFullLength() throws {
        let url = directory.appendingPathComponent("tone.m4a")
        do {
            try autoreleasepool {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                ]
                let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                           interleaved: false)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
                buffer.frameLength = 44_100
                for c in 0..<2 {
                    for f in 0..<44_100 { buffer.floatChannelData![c][f] = Float(0.5 * sin(2 * .pi * 440 * Double(f) / 44_100)) }
                }
                try file.write(from: buffer)
            }
        } catch {
            throw XCTSkip("AAC encoder unavailable: \(error)")
        }
        let decoder = try TrackDecoder(url: url)
        let out = decodeAll(decoder)
        let frames = out.count / 2
        XCTAssertEqual(frames, 44_100, accuracy: 2048)
        // The last 50 ms still carry the tone.
        let tail = stride(from: 2 * (frames - 2205), to: 2 * (frames - 64), by: 2).map { abs(out[$0]) }.max() ?? 0
        XCTAssertGreaterThan(tail, 0.3)
    }

    // MARK: Playlist (no engine)

    func testAddFolderIsRecursiveSortedAndFiltered() throws {
        let silence: (Int, Int) -> Float = { _, _ in 0 }
        try writeWAV("music/b.wav", sampleRate: rate, channels: 2, frames: 100, sample: silence)
        try writeWAV("music/sub/a.aif.wav", sampleRate: rate, channels: 2, frames: 100, sample: silence)
        try writeWAV("music/a.wav", sampleRate: rate, channels: 2, frames: 100, sample: silence)
        try Data("x".utf8).write(to: directory.appendingPathComponent("music/notes.txt"))
        let single = try writeWAV("single.WAV", sampleRate: rate, channels: 2, frames: 100, sample: silence)

        let source = FileSource()
        source.add(urls: [single, directory.appendingPathComponent("music", isDirectory: true)])
        let names = source.state.items.map { $0.url.lastPathComponent }
        XCTAssertEqual(names, ["single.WAV", "a.wav", "b.wav", "a.aif.wav"])
        XCTAssertEqual(source.state.items.map(\.title), ["single", "a", "b", "a.aif"])
    }

    func testInactiveTransportOnlyMovesSelection() throws {
        let a = try writeWAV("a.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.1 }
        let b = try writeWAV("b.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.2 }
        let source = FileSource()
        source.add(urls: [a, b])
        XCTAssertNil(source.state.currentIndex)
        source.next()
        XCTAssertEqual(source.state.currentIndex, 0)
        source.next()
        XCTAssertEqual(source.state.currentIndex, 1)
        source.seek(toSec: 1.25)
        XCTAssertEqual(source.state.positionSec, 1.25)
        source.previous()
        XCTAssertEqual(source.state.currentIndex, 0, "<= 3 s in: previous track")
        XCTAssertEqual(source.state.positionSec, 0)
        source.seek(toSec: 4)
        source.previous()
        XCTAssertEqual(source.state.currentIndex, 0, "> 3 s in: restart the track")
        XCTAssertEqual(source.state.positionSec, 0)
        source.next()
        source.play()
        XCTAssertFalse(source.state.isPlaying)
        source.playItem(id: source.state.items[0].id)
        XCTAssertEqual(source.state.currentIndex, 0)
        XCTAssertFalse(source.state.isPlaying)
        source.remove(ids: [source.state.items[0].id])
        XCTAssertEqual(source.state.items.map { $0.url.lastPathComponent }, ["b.wav"])
        XCTAssertEqual(source.state.currentIndex, 0)
        source.clear()
        XCTAssertTrue(source.state.items.isEmpty)
        XCTAssertNil(source.state.currentIndex)
    }

    // MARK: FileSource on an engine

    func testPlayProducesThreeSecondsAhead() throws {
        let url = try writeWAV("five.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, f in
            Float(f % 100) / 100
        }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url])
        engine.setSource(source)
        defer { engine.setSource(nil) }
        XCTAssertTrue(engine.currentSource === source)
        XCTAssertEqual(engine.nowPlaying.source, .files)

        let before = HostClock.nowNs()
        source.play()
        let returned = HostClock.nowNs()
        settle(engine)
        let after = HostClock.nowNs()
        XCTAssertLessThan(returned - before, 20_000_000, "play() must not decode on the caller's thread")
        XCTAssertTrue(source.state.isPlaying)
        engine.queue.sync {
            guard let segment = engine.openSegment else { return XCTFail("no open segment") }
            XCTAssertEqual(segment.startFrame, 0)
            XCTAssertEqual(segment.framesPerSecond, rate)
            XCTAssertGreaterThanOrEqual(segment.anchorHostNs, before + AppConstants.commandDelayNs)
            XCTAssertLessThanOrEqual(segment.anchorHostNs, after + AppConstants.commandDelayNs)
            // The command itself only decodes a little past the anchor; the tick does the rest.
            let heardEnd = segment.hostNs(atFrame: Double(engine.producedEnd))
            XCTAssertGreaterThanOrEqual(heardEnd, segment.anchorHostNs + FileSource.startLeadNs)
        }
        // The 20 ms tick fills the lead: produced until fileLeadNs past the pump time, overshooting
        // by at most one block.
        XCTAssertTrue(waitUntil(timeout: 2) {
            engine.queue.sync {
                guard let segment = engine.openSegment else { return false }
                return segment.hostNs(atFrame: Double(engine.producedEnd)) >= HostClock.nowNs() + AppConstants.fileLeadNs - 30_000_000
            }
        }, "the lead was never filled")
        engine.queue.sync {
            guard let segment = engine.openSegment else { return XCTFail("no open segment") }
            XCTAssertLessThanOrEqual(segment.hostNs(atFrame: Double(engine.producedEnd)),
                                     HostClock.nowNs() + AppConstants.fileLeadNs + blockNs)
        }
        let nowPlaying = engine.nowPlaying
        XCTAssertTrue(nowPlaying.isPlaying)
        XCTAssertEqual(nowPlaying.tracks.count, 1)
        XCTAssertEqual(nowPlaying.tracks.first?.streamStartFrame, 0)
        XCTAssertEqual(nowPlaying.tracks.first?.trackOffsetSec, 0)
        XCTAssertEqual(nowPlaying.tracks.first?.durationSec ?? 0, 5, accuracy: 1e-9)
        // The stream holds the file's samples from frame 0.
        let head = readRing(engine, from: 0, frames: 300)
        for f in 0..<300 { XCTAssertEqual(head[2 * f], Float(f % 100) / 100, accuracy: 1e-6) }

        // The 20 ms pump keeps the lead as time passes.
        Thread.sleep(forTimeInterval: 0.3)
        let sleptUntil = HostClock.nowNs()
        Thread.sleep(forTimeInterval: 0.1)
        engine.queue.sync {
            guard let segment = engine.openSegment else { return XCTFail("no open segment") }
            XCTAssertGreaterThanOrEqual(segment.hostNs(atFrame: Double(engine.producedEnd)),
                                        sleptUntil + AppConstants.fileLeadNs)
        }
    }

    func testPauseEndsSegmentAfterCommandDelayAndRewinds() throws {
        let url = try writeWAV("five.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.25 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.play()
        Thread.sleep(forTimeInterval: 0.4)
        let before = HostClock.nowNs()
        source.pause()
        settle(engine)
        let after = HostClock.nowNs()

        let segments = engine.segments
        XCTAssertEqual(segments.count, 1)
        let segment = try XCTUnwrap(segments.first)
        let end = try XCTUnwrap(segment.endFrame)
        let lower = Int64(floor(segment.frame(atHostNs: before + AppConstants.commandDelayNs)))
        let upper = Int64(floor(segment.frame(atHostNs: after + AppConstants.commandDelayNs)))
        XCTAssertGreaterThanOrEqual(end, lower)
        XCTAssertLessThanOrEqual(end, upper)
        XCTAssertGreaterThan(end, Int64(0.3 * rate), "about 0.4 s played")

        let state = source.state
        XCTAssertFalse(state.isPlaying)
        XCTAssertEqual(state.currentIndex, 0)
        let expected = Double(end - segment.startFrame) / rate
        XCTAssertEqual(state.positionSec, expected, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(source.decoderPositionSec), expected, accuracy: 1e-9)
        XCTAssertFalse(engine.nowPlaying.isPlaying)
        XCTAssertNil(engine.queue.sync { engine.openSegment })

        // Resume: a new segment starts at the next unproduced frame from the paused position.
        let producedBefore = engine.producedEnd
        source.play()
        settle(engine)
        let resumed = try XCTUnwrap(engine.queue.sync { engine.openSegment })
        XCTAssertEqual(resumed.id, segment.id + 1)
        XCTAssertEqual(resumed.startFrame, producedBefore)
        let span = try XCTUnwrap(source.trackSpans.last)
        XCTAssertEqual(span.streamStartFrame, producedBefore)
        XCTAssertEqual(span.trackOffsetSec, expected, accuracy: 1e-9)
    }

    func testNextCreatesNewSegmentAtSameInstant() throws {
        let a = try writeWAV("a.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.1 }
        let b = try writeWAV("b.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in -0.2 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [a, b])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.play()
        Thread.sleep(forTimeInterval: 0.4)  // audible (a command still pending would be replaced)
        let producedBefore = engine.queue.sync { engine.producedEnd }
        source.next()
        settle(engine)

        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [1, 2])
        let first = segments[0], second = segments[1]
        let end = try XCTUnwrap(first.endFrame)
        XCTAssertNil(second.endFrame)
        XCTAssertGreaterThanOrEqual(second.startFrame, producedBefore)
        XCTAssertGreaterThanOrEqual(second.startFrame, end)
        // The old segment stops (within one frame) where the new one starts.
        let gapNs = second.anchorHostNs - first.hostNs(atFrame: Double(end))
        XCTAssertGreaterThanOrEqual(gapNs, 0)
        XCTAssertLessThanOrEqual(gapNs, Int64(1e9 / rate) + 1)

        var state = source.state
        XCTAssertTrue(state.isPlaying)
        XCTAssertEqual(state.currentIndex, 0, "a is still heard (and shown) until the command takes effect")
        sleep(untilHostNs: second.anchorHostNs + 10_000_000)
        state = source.state
        XCTAssertEqual(state.currentIndex, 1)
        let span = try XCTUnwrap(source.trackSpans.last)
        XCTAssertEqual(span.streamStartFrame, second.startFrame)
        XCTAssertEqual(span.trackOffsetSec, 0)
        XCTAssertEqual(span.title, state.items[1].title)
        XCTAssertEqual(readRing(engine, from: second.startFrame, frames: 1)[0], -0.2, accuracy: 1e-6)
    }

    func testSeekWhilePlayingStartsNewSegmentAtPosition() throws {
        let url = try writeWAV("ramp.wav", sampleRate: rate, channels: 2, frames: 44_100 * 6) { _, f in
            Float(f) / Float(44_100 * 6)
        }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.play()
        source.seek(toSec: 4.0)
        settle(engine)
        XCTAssertTrue(waitForProductionEnd(engine))
        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [2], "the seek replaced the not-yet-audible play")
        let segment = try XCTUnwrap(segments.last)
        let span = try XCTUnwrap(source.trackSpans.last)
        XCTAssertEqual(span.trackOffsetSec, 4.0, accuracy: 1e-9)
        XCTAssertEqual(span.streamStartFrame, segment.startFrame)
        XCTAssertEqual(readRing(engine, from: segment.startFrame, frames: 1)[0], Float(4 * 44_100) / Float(44_100 * 6),
                       accuracy: 1e-6)
        // Only 2 s of track left: production finished and the segment closed after the last frame.
        XCTAssertEqual(segment.endFrame, segment.startFrame + 2 * 44_100)
    }

    func testGaplessTransitionCreatesContiguousSpans() throws {
        let a = try writeWAV("a.wav", sampleRate: rate, channels: 2, frames: 22_050) { _, _ in 0.25 }
        let b = try writeWAV("b.wav", sampleRate: rate, channels: 2, frames: 30_870) { _, _ in -0.5 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [a, b])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.play()
        settle(engine)
        XCTAssertTrue(waitForProductionEnd(engine))
        let spans = source.trackSpans
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans.map(\.streamStartFrame), [0, 22_050])
        XCTAssertEqual(spans.map(\.trackOffsetSec), [0, 0])
        XCTAssertEqual(spans.map(\.title), source.state.items.map(\.title))
        XCTAssertEqual(engine.nowPlaying.tracks.count, 2)

        XCTAssertEqual(engine.queue.sync { engine.producedEnd }, 52_920)
        let segment = try XCTUnwrap(engine.segments.last)
        XCTAssertEqual(segment.startFrame, 0)
        XCTAssertEqual(segment.endFrame, 52_920, "segment ends after the last frame of the playlist")

        let boundary = readRing(engine, from: 22_049, frames: 2)
        XCTAssertEqual(boundary, [0.25, 0.25, -0.5, -0.5])
    }

    func testPlaylistEndStopsAndReturnsToFirstTrack() throws {
        let a = try writeWAV("a.wav", sampleRate: rate, channels: 2, frames: 4410) { _, _ in 0.1 }
        let b = try writeWAV("b.wav", sampleRate: rate, channels: 2, frames: 4410) { _, _ in 0.2 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [a, b])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.playItem(id: source.state.items[1].id)
        settle(engine)
        XCTAssertTrue(source.state.isPlaying)
        XCTAssertEqual(source.trackSpans.count, 1, "only b plays (no wrap without repeatAll)")
        // 250 ms command delay + 100 ms of audio, then the stop.
        XCTAssertTrue(waitUntil(timeout: 3) { !source.state.isPlaying })
        let state = source.state
        XCTAssertEqual(state.currentIndex, 0)
        XCTAssertEqual(state.positionSec, 0)
        XCTAssertFalse(engine.nowPlaying.isPlaying)
    }

    func testRepeatAllWrapsToFirstTrack() throws {
        let a = try writeWAV("a.wav", sampleRate: rate, channels: 2, frames: 44_100) { _, _ in 0.1 }
        let b = try writeWAV("b.wav", sampleRate: rate, channels: 2, frames: 44_100) { _, _ in 0.2 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [a, b])
        source.repeatAll = true
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.play()
        XCTAssertTrue(waitUntil(timeout: 3) { source.trackSpans.count >= 3 })
        let spans = source.trackSpans
        XCTAssertGreaterThanOrEqual(spans.count, 3)
        XCTAssertEqual(Array(spans.prefix(3).map(\.streamStartFrame)), [0, 44_100, 88_200])
        XCTAssertNil(engine.segments.last?.endFrame, "never ends while repeating")
    }

    func testUnreadableFileIsSkippedWithError() throws {
        let bad = directory.appendingPathComponent("bad.mp3")
        try Data(repeating: 0x5A, count: 2048).write(to: bad)
        let good = try writeWAV("good.wav", sampleRate: rate, channels: 2, frames: 44_100 * 4) { _, _ in 0.3 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [bad, good])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        source.play()
        settle(engine)
        let state = source.state
        XCTAssertTrue(state.isPlaying)
        XCTAssertNotNil(state.error)
        XCTAssertEqual(source.trackSpans.map(\.title), ["good"])
        XCTAssertEqual(readRing(engine, from: 0, frames: 1)[0], 0.3, accuracy: 1e-6)
    }

    func testNothingPlayableDoesNotStart() throws {
        let bad = directory.appendingPathComponent("bad.wav")
        try Data(repeating: 0x11, count: 512).write(to: bad)
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [bad])
        engine.setSource(source)
        defer { engine.setSource(nil) }
        source.play()
        settle(engine)
        XCTAssertFalse(source.state.isPlaying)
        XCTAssertNotNil(source.state.error)
        XCTAssertTrue(engine.segments.isEmpty)
    }

    func testDeactivateKeepsPositionAndResumesOnPlay() throws {
        let url = try writeWAV("five.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.1 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url])
        engine.setSource(source)
        source.play()
        Thread.sleep(forTimeInterval: 0.35)
        engine.setSource(nil)

        let paused = source.state
        XCTAssertFalse(paused.isPlaying)
        XCTAssertGreaterThan(paused.positionSec, 0.2)
        XCTAssertNil(engine.queue.sync { engine.openSegment })
        XCTAssertEqual(engine.nowPlaying.source, SourceKind.none)

        engine.setSource(source)
        defer { engine.setSource(nil) }
        XCTAssertFalse(source.state.isPlaying, "activation alone doesn't resume")
        source.play()
        settle(engine)
        let span = try XCTUnwrap(source.trackSpans.last)
        XCTAssertEqual(span.trackOffsetSec, paused.positionSec, accuracy: 1e-9)
    }

    func testStateFollowsTheTimelineWhilePlaying() throws {
        let url = try writeWAV("five.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.1 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url])
        engine.setSource(source)
        defer { engine.setSource(nil) }
        source.seek(toSec: 1.0)
        source.play()
        settle(engine)
        XCTAssertEqual(source.state.positionSec, 1.0, accuracy: 1e-9, "not audible yet: stored position")
        Thread.sleep(forTimeInterval: 0.5)
        let anchor = try XCTUnwrap(engine.segments.last).anchorHostNs
        let before = HostClock.nowNs()
        let state = source.state
        let after = HostClock.nowNs()
        // Audible since the anchor: position = 1 s + time since the anchor.
        XCTAssertGreaterThanOrEqual(state.positionSec, 1.0 + Double(before - anchor) / 1e9 - 1e-6)
        XCTAssertLessThanOrEqual(state.positionSec, 1.0 + Double(after - anchor) / 1e9 + 1e-6)
        XCTAssertEqual(state.durationSec ?? 0, 5, accuracy: 1e-9)
        XCTAssertEqual(state.currentIndex, 0)

        let changed = expectation(description: "periodic state while playing")
        changed.assertForOverFulfill = false
        source.onStateChange = { state in
            XCTAssertTrue(Thread.isMainThread)
            if state.isPlaying { changed.fulfill() }
        }
        wait(for: [changed], timeout: 2)
        source.onStateChange = nil
    }

    func testRemovingTheAudibleTrackContinuesWithTheNextOne() throws {
        let a = try writeWAV("a.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.1 }
        let b = try writeWAV("b.wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.2 }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [a, b])
        engine.setSource(source)
        defer { engine.setSource(nil) }
        source.play()
        source.remove(ids: [source.state.items[0].id])
        settle(engine)

        let open = try XCTUnwrap(engine.queue.sync { engine.openSegment })
        XCTAssertEqual(open.id, 2)
        XCTAssertTrue(source.state.isPlaying)
        XCTAssertEqual(source.state.items.count, 1)
        XCTAssertEqual(source.trackSpans.last?.title, "b")
        XCTAssertEqual(source.trackSpans.last?.trackOffsetSec, 0)
        XCTAssertEqual(readRing(engine, from: open.startFrame, frames: 1)[0], 0.2, accuracy: 1e-6)
    }

    func testRemovingAnotherTrackDoesNotInterruptPlayback() throws {
        let urls = try (0..<3).map { i in
            try writeWAV("t\(i).wav", sampleRate: rate, channels: 2, frames: 44_100 * 5) { _, _ in 0.1 }
        }
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: urls)
        engine.setSource(source)
        defer { engine.setSource(nil) }
        source.play()
        source.remove(ids: [source.state.items[2].id])
        source.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        settle(engine)
        XCTAssertEqual(engine.segments.map(\.id), [1])
        XCTAssertNil(engine.segments.first?.endFrame)
        XCTAssertEqual(source.state.items.map(\.title), ["t1", "t0"])
        XCTAssertTrue(source.state.isPlaying)
    }

    // MARK: Commands apply to what is heard; rapid commands coalesce

    /// Track whose sample at frame f is `base + f / (rate * 100)`: the value tells track and position.
    private func rampTrack(_ name: String, seconds: Double, base: Float) throws -> URL {
        let rate = self.rate
        return try writeWAV(name, sampleRate: rate, channels: 2, frames: Int(seconds * rate)) { _, f in
            base + Float(Double(f) / (rate * 100))
        }
    }

    private func startPlaying(_ urls: [URL]) throws -> (HostEngine, FileSource, SegmentInfo) {
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: urls)
        engine.setSource(source)
        source.play()
        settle(engine)
        let segment = try XCTUnwrap(engine.segments.last)
        return (engine, source, segment)
    }

    func testNextInTheLastMomentsOfATrackGoesToTheFollowingTrack() throws {
        let urls = [try rampTrack("a.wav", seconds: 1, base: 0.1), try rampTrack("b.wav", seconds: 5, base: -0.2),
                    try rampTrack("c.wav", seconds: 5, base: 0.5)]
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        sleep(untilHostNs: segment.anchorHostNs + 780_000_000)
        XCTAssertEqual(source.state.currentIndex, 0, "a is heard and shown")
        let issued = HostClock.nowNs()
        source.next()
        settle(engine)
        // Once the command has taken effect, b plays from (near) its start: it is not skipped.
        let heardThen = try XCTUnwrap(heard(engine, atHostNs: issued + AppConstants.commandDelayNs + 20_000_000))
        XCTAssertEqual(heardThen.title, "b")
        XCTAssertLessThan(heardThen.positionSec, 0.5)
    }

    func testSeekInTheLastMomentsOfATrackSeeksThatTrack() throws {
        let urls = [try rampTrack("a.wav", seconds: 1, base: 0.1), try rampTrack("b.wav", seconds: 5, base: -0.2)]
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        sleep(untilHostNs: segment.anchorHostNs + 780_000_000)
        source.seek(toSec: 0.2)
        settle(engine)
        let newest = try XCTUnwrap(engine.segments.last)
        XCTAssertNotEqual(newest.id, segment.id)
        let span = try XCTUnwrap(source.trackSpans.first { $0.streamStartFrame == newest.startFrame })
        XCTAssertEqual(span.title, "a")
        XCTAssertEqual(span.trackOffsetSec, 0.2, accuracy: 1e-9)
        XCTAssertEqual(readRing(engine, from: newest.startFrame, frames: 1)[0], 0.1 + 0.002, accuracy: 1e-5)
    }

    func testSecondNextWhileTheFirstIsPendingSkipsTwoTracks() throws {
        let urls = [try rampTrack("a.wav", seconds: 5, base: 0.1), try rampTrack("b.wav", seconds: 5, base: -0.2),
                    try rampTrack("c.wav", seconds: 5, base: 0.5)]
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        sleep(untilHostNs: segment.anchorHostNs + 1_000_000_000)
        source.next()
        Thread.sleep(forTimeInterval: 0.05)
        source.next()
        settle(engine)

        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [segment.id, segment.id + 2], "b's segment was replaced before it played")
        let first = segments[0], newest = segments[1]
        // a plays on until c starts: no snippet of b, no gap.
        let end = try XCTUnwrap(first.endFrame)
        XCTAssertEqual(Double(newest.anchorHostNs - first.hostNs(atFrame: Double(end))), 0, accuracy: 1e9 / rate + 1)
        XCTAssertEqual(readRing(engine, from: end - 1, frames: 1)[0], 0.1, accuracy: 0.06, "a's own material")
        XCTAssertEqual(source.trackSpans.map(\.title), ["a", "c"])
        XCTAssertEqual(readRing(engine, from: newest.startFrame, frames: 1)[0], 0.5, accuracy: 1e-5)
    }

    func testRapidNextsPlayNoSnippetsOfTheSkippedTracks() throws {
        let urls = try (0..<5).map { try rampTrack("t\($0).wav", seconds: 5, base: Float($0) * 0.15 - 0.3) }
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        sleep(untilHostNs: segment.anchorHostNs + 500_000_000)
        let firstIssued = HostClock.nowNs()
        for k in 0..<3 {
            if k > 0 { Thread.sleep(forTimeInterval: 0.04) }
            source.next()
        }
        settle(engine)
        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [segment.id, segment.id + 3])
        let first = segments[0], newest = segments[1]
        let endNs = first.hostNs(atFrame: Double(try XCTUnwrap(first.endFrame)))
        XCTAssertGreaterThanOrEqual(endNs, firstIssued + AppConstants.commandDelayNs + 60_000_000,
                                    "t0 keeps playing until the last command takes effect")
        XCTAssertEqual(Double(newest.anchorHostNs - endNs), 0, accuracy: 1e9 / rate + 1)
        XCTAssertEqual(source.trackSpans.map(\.title), ["t0", "t3"])
        XCTAssertEqual(source.state.items.firstIndex { $0.title == "t3" }, 3)
    }

    func testCommandAboutToTakeEffectIsNotReplaced() throws {
        let urls = [try rampTrack("a.wav", seconds: 5, base: 0.1), try rampTrack("b.wav", seconds: 5, base: -0.2),
                    try rampTrack("c.wav", seconds: 5, base: 0.5)]
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        sleep(untilHostNs: segment.anchorHostNs + 500_000_000)
        source.next()
        Thread.sleep(forTimeInterval: 0.2)  // b starts in < pendingGuardNs: renderers may be on it already
        source.next()
        settle(engine)
        XCTAssertEqual(engine.segments.map(\.id), [segment.id, segment.id + 1, segment.id + 2])
        XCTAssertEqual(source.trackSpans.last?.title, "c")
    }

    func testPauseWhileASeekIsPendingKeepsTheSeekTarget() throws {
        let url = try rampTrack("long.wav", seconds: 10, base: 0.1)
        let (engine, source, segment) = try startPlaying([url])
        defer { engine.setSource(nil) }
        sleep(untilHostNs: segment.anchorHostNs + 500_000_000)
        source.seek(toSec: 6.0)
        Thread.sleep(forTimeInterval: 0.03)
        source.pause()
        settle(engine)
        let state = source.state
        XCTAssertFalse(state.isPlaying)
        XCTAssertEqual(state.positionSec, 6.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(source.decoderPositionSec), 6.0, accuracy: 1e-9)
        XCTAssertEqual(engine.segments.map(\.id), [segment.id], "the seek's segment never plays")
        XCTAssertNotNil(engine.segments.first?.endFrame)
    }

    // MARK: Playlist edits that concern produced tracks

    func testRemovingAShortTrackAlreadyProducedTakesEffect() throws {
        let urls = [try rampTrack("a.wav", seconds: 2, base: 0.1), try rampTrack("b.wav", seconds: 0.5, base: -0.2),
                    try rampTrack("c.wav", seconds: 5, base: 0.5)]
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        XCTAssertTrue(waitUntil(timeout: 2) { source.trackSpans.map(\.title) == ["a", "b", "c"] }, "\(source.trackSpans)")
        let bStart = try XCTUnwrap(source.trackSpans.first { $0.title == "b" }).streamStartFrame
        sleep(untilHostNs: segment.anchorHostNs + 300_000_000)
        source.remove(ids: [source.state.items[1].id])
        settle(engine)

        let segments = engine.segments
        XCTAssertEqual(segments.count, 2)
        XCTAssertLessThan(try XCTUnwrap(segments[0].endFrame), bStart, "b is never heard")
        let newest = segments[1]
        XCTAssertTrue(waitUntil(timeout: 2) {
            source.trackSpans.filter { $0.streamStartFrame >= newest.startFrame }.map(\.title) == ["a", "c"]
        }, "\(source.trackSpans)")
        XCTAssertEqual(source.state.items.map(\.title), ["a", "c"])
    }

    func testMovingAShortTrackAlreadyProducedTakesEffect() throws {
        let urls = [try rampTrack("a.wav", seconds: 2, base: 0.1), try rampTrack("b.wav", seconds: 0.5, base: -0.2),
                    try rampTrack("c.wav", seconds: 0.5, base: 0.3), try rampTrack("d.wav", seconds: 5, base: 0.5)]
        let (engine, source, segment) = try startPlaying(urls)
        defer { engine.setSource(nil) }
        XCTAssertTrue(waitUntil(timeout: 2) { source.trackSpans.map(\.title) == ["a", "b", "c", "d"] },
                      "\(source.trackSpans)")
        sleep(untilHostNs: segment.anchorHostNs + 300_000_000)
        source.move(fromOffsets: IndexSet(integer: 1), toOffset: 4)
        settle(engine)
        XCTAssertEqual(source.state.items.map(\.title), ["a", "c", "d", "b"])
        let newest = try XCTUnwrap(engine.segments.last)
        XCTAssertNotEqual(newest.id, segment.id)
        XCTAssertTrue(waitUntil(timeout: 2) {
            source.trackSpans.filter { $0.streamStartFrame >= newest.startFrame }.map(\.title) == ["a", "c", "d"]
        }, "\(source.trackSpans)")
    }

    func testTrackAddedAfterTheLastTrackWasProducedStillPlays() throws {
        let a = try rampTrack("a.wav", seconds: 2, base: 0.1)
        let b = try rampTrack("b.wav", seconds: 5, base: -0.2)
        let (engine, source, segment) = try startPlaying([a])
        defer { engine.setSource(nil) }
        XCTAssertTrue(waitForProductionEnd(engine), "a is shorter than the lead: produced at once")
        Thread.sleep(forTimeInterval: 0.1)
        source.add(urls: [b])
        XCTAssertTrue(waitUntil(timeout: 1) { source.trackSpans.count == 2 }, "\(source.trackSpans)")

        // Gapless: the same segment continues with b right after a's last frame.
        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [segment.id])
        XCTAssertNil(segments.last?.endFrame)
        let spans = source.trackSpans
        XCTAssertEqual(spans.map(\.title), ["a", "b"])
        XCTAssertEqual(spans[1].streamStartFrame, 88_200)
        XCTAssertEqual(readRing(engine, from: 88_200, frames: 1)[0], -0.2, accuracy: 1e-6)

        sleep(untilHostNs: segment.anchorHostNs + 2_300_000_000)
        let state = source.state
        XCTAssertTrue(state.isPlaying, "playback continues past a's end")
        XCTAssertEqual(state.currentIndex, 1)
    }

    func testRepeatTurnedOnAfterTheLastTrackWasProducedLoops() throws {
        let a = try rampTrack("a.wav", seconds: 1, base: 0.1)
        let (engine, source, segment) = try startPlaying([a])
        defer { engine.setSource(nil) }
        XCTAssertTrue(waitForProductionEnd(engine))
        source.repeatAll = true
        XCTAssertTrue(waitUntil(timeout: 1) { source.trackSpans.count >= 2 }, "\(source.trackSpans)")
        XCTAssertEqual(Array(source.trackSpans.prefix(2).map(\.streamStartFrame)), [0, 44_100])
        XCTAssertEqual(engine.segments.first?.id, segment.id)
        XCTAssertNil(engine.segments.last?.endFrame)
    }

    func testTrackMovedAfterTheLastProducedOneStillPlays() throws {
        let a = try rampTrack("a.wav", seconds: 1, base: 0.1)
        let b = try rampTrack("b.wav", seconds: 1, base: -0.2)
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [a, b])
        engine.setSource(source)
        defer { engine.setSource(nil) }
        source.playItem(id: source.state.items[1].id)
        settle(engine)
        XCTAssertTrue(waitForProductionEnd(engine))
        source.move(fromOffsets: IndexSet(integer: 0), toOffset: 2)  // [b, a]: a now follows b
        XCTAssertTrue(waitUntil(timeout: 1) { source.trackSpans.map(\.title) == ["b", "a"] }, "\(source.trackSpans)")
        XCTAssertTrue(source.state.isPlaying)
    }

    // MARK: Transport stays off the caller's thread

    func testTransportCallsReturnWithoutDecoding() throws {
        // 96 kHz needs the expensive sample-rate conversion.
        let url = try writeWAV("hires.wav", sampleRate: 96_000, channels: 2, frames: 96_000 * 6,
                               sample: sine(440, 0.3, rate: 96_000))
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url, url])
        engine.setSource(source)
        defer { engine.setSource(nil) }

        var longest: Int64 = 0
        func timed(_ body: () -> Void) {
            let start = HostClock.nowNs()
            body()
            longest = max(longest, HostClock.nowNs() - start)
        }
        timed { source.play() }
        Thread.sleep(forTimeInterval: 0.3)
        timed { source.seek(toSec: 2) }
        Thread.sleep(forTimeInterval: 0.3)
        timed { source.next() }
        XCTAssertLessThan(longest, 20_000_000, "transport calls must return without decoding")
        settle(engine)
        let segment = try XCTUnwrap(engine.segments.last)
        XCTAssertGreaterThanOrEqual(segment.hostNs(atFrame: Double(engine.producedEnd)),
                                    segment.anchorHostNs + FileSource.startLeadNs, "first frames ready ahead of the anchor")
        XCTAssertTrue(waitUntil(timeout: 2) {
            engine.queue.sync {
                guard let open = engine.openSegment else { return false }
                return open.hostNs(atFrame: Double(engine.producedEnd)) >= HostClock.nowNs() + AppConstants.fileLeadNs - 30_000_000
            }
        }, "the tick fills the lead")
    }

    // MARK: Damaged files

    /// 10 s AAC tone with `bytes` overwritten from `fraction` of the file (nil: undamaged).
    private func damagedAAC(_ name: String, from fraction: Double, to endFraction: Double) throws -> URL {
        let url = directory.appendingPathComponent(name)
        do {
            try autoreleasepool {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                ]
                let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                           interleaved: false)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 441_000))
                buffer.frameLength = 441_000
                for c in 0..<2 {
                    for f in 0..<441_000 { buffer.floatChannelData![c][f] = Float(0.5 * sin(2 * .pi * 440 * Double(f) / 44_100)) }
                }
                try file.write(from: buffer)
            }
        } catch {
            throw XCTSkip("AAC encoder unavailable: \(error)")
        }
        var data = try Data(contentsOf: url)
        let start = Int(Double(data.count) * fraction), end = Int(Double(data.count) * endFraction)
        for i in start..<end { data[i] = UInt8(truncatingIfNeeded: i &* 7919 &+ 13) }
        try data.write(to: url)
        return url
    }

    func testDecoderSkipsDamagedAudioAndReportsIt() throws {
        let url = try damagedAAC("damaged.m4a", from: 0.5, to: 0.5 + 4096.0 / 245_000)
        let decoder = try TrackDecoder(url: url)
        let out = decodeAll(decoder)
        XCTAssertGreaterThan(out.count / 2, 9 * 44_100, "decoding continues after the damaged region")
        XCTAssertLessThan(out.count / 2, 441_000, "the damaged region is skipped")
        XCTAssertEqual(decoder.takeReadIssue(), .skippedDamagedAudio)
        XCTAssertNil(decoder.takeReadIssue(), "reported once")
    }

    func testDecoderReportsAnUnreadableRest() throws {
        let url = try damagedAAC("broken.m4a", from: 0.5, to: 1.0)
        let decoder = try TrackDecoder(url: url)
        let out = decodeAll(decoder)
        XCTAssertLessThan(out.count / 2, 7 * 44_100)
        XCTAssertGreaterThan(out.count / 2, 3 * 44_100)
        XCTAssertEqual(decoder.takeReadIssue(), .unreadable)
    }

    func testDamagedAudioWhilePlayingSetsTheError() throws {
        let url = try damagedAAC("damaged.m4a", from: 0.5, to: 0.5 + 4096.0 / 245_000)
        let engine = makeEngine()
        let source = FileSource()
        source.add(urls: [url])
        engine.setSource(source)
        defer { engine.setSource(nil) }
        source.seek(toSec: 4.5)
        source.play()
        XCTAssertTrue(waitUntil(timeout: 3) { source.state.error != nil }, "no error shown")
        XCTAssertTrue(source.state.error?.contains("damaged") ?? false, "\(source.state.error ?? "")")
        XCTAssertTrue(source.state.isPlaying, "playback continues after the damaged region")
    }

    // MARK: ClickSource

    func testClickSourceClicksOnHalfSecondGrid() throws {
        let engine = makeEngine()
        engine.queue.sync {
            var silence = [Float](repeating: 0, count: 2 * 1000)
            _ = silence.withUnsafeMutableBufferPointer { engine.append(interleaved: $0.baseAddress!, frames: 1000) }
        }
        let clicks = ClickSource()
        let activatedAt = HostClock.nowNs()
        engine.setSource(clicks)
        defer { engine.setSource(nil) }

        let segment = try XCTUnwrap(engine.queue.sync { engine.openSegment })
        XCTAssertEqual(segment.startFrame, 1000)
        let heardEnd = segment.hostNs(atFrame: Double(engine.producedEnd))
        XCTAssertGreaterThanOrEqual(heardEnd, activatedAt + AppConstants.fileLeadNs)
        XCTAssertLessThanOrEqual(heardEnd, HostClock.nowNs() + AppConstants.fileLeadNs + blockNs)
        XCTAssertEqual(engine.nowPlaying.source, .clicks)
        XCTAssertEqual(engine.nowPlaying.tracks.first?.title, "Sync test clicks")
        XCTAssertEqual(engine.nowPlaying.tracks.first?.streamStartFrame, 1000)

        for k in 0..<5 {
            let start = segment.startFrame + Int64(k) * 22_050
            let click = readRing(engine, from: start, frames: 353)
            let peak = stride(from: 0, to: click.count, by: 2).prefix(40).map { abs(click[$0]) }.max() ?? 0
            XCTAssertGreaterThan(peak, 0.3, "click \(k)")
            XCTAssertEqual(click[0], 0)
            for f in 0..<353 { XCTAssertEqual(click[2 * f], click[2 * f + 1]) }
            let crossings = positiveZeroCrossings(click, channel: 0, frames: 0..<353)
            XCTAssertEqual(crossings, k % 4 == 0 ? 24 : 16, accuracy: 1, "click \(k) frequency")
            let gap = readRing(engine, from: start + 400, frames: 21_000)
            XCTAssertTrue(gap.allSatisfy { $0 == 0 }, "silence between clicks")
        }

        engine.setSource(nil)
        XCTAssertNil(engine.queue.sync { engine.openSegment })
        XCTAssertEqual(engine.nowPlaying.source, SourceKind.none)
    }

    func testClickRenderMatchesWaveform() {
        var out = [Float](repeating: 1, count: 2 * 400)
        out.withUnsafeMutableBufferPointer { ClickSource.render(into: $0.baseAddress!, relativeStart: 22_050, frames: 400) }
        for f in 0..<400 {
            let t = Double(f) / 44_100
            let expected = t < 0.008 ? 0.8 * sin(2 * .pi * 2000 * t) * exp(-t / 0.0015) : 0
            XCTAssertEqual(Double(out[2 * f]), expected, accuracy: 1e-6)
        }
    }
}
