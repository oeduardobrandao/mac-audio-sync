import XCTest
@testable import MacAudioSyncKit

final class WireProtocolTests: XCTestCase {
    // MARK: Fixtures

    private static let status = StatusMsg(
        clockSynced: true, clockRttMs: 1.25, clockJitterMs: 0.031, syncErrorMs: -0.4, playing: true,
        bufferedMs: 2875.5, underruns: 3, channelMode: .left, volume: 0.8, trimMs: -1.5,
        outputDevice: "MacBook Pro Speakers", outputLatencyMs: 23.1)

    private static func allMessages(rng: inout WireTestRNG) -> [WireMessage] {
        [
            .hello(HelloMsg(deviceName: "Eduardo’s MacBook Air ✨", deviceID: "6F1C-42", appVersion: "1.0")),
            .welcome(WelcomeMsg(hostName: "Studio Mac", sessionID: "8E5B2C1A-0D4F-4C7E-9A61-3F0B9D2E7C55", timePort: 52741)),
            .timeline(TimelineMsg(segments: [])),
            .timeline(TimelineMsg(segments: [
                SegmentInfo(id: 1, startFrame: 0, endFrame: 441_000, anchorHostNs: 1_234_567_890_123_456_789,
                            anchorFrame: 0, framesPerSecond: 44_100),
                SegmentInfo(id: 2, startFrame: 441_000, endFrame: nil, anchorHostNs: 5,
                            anchorFrame: 441_000.375, framesPerSecond: 48_000.0123),
            ])),
            .audio(AudioChunk(startFrame: 123_456_789_012, frameCount: 3, samples: rng.bytes(12))),
            .nowPlaying(NowPlayingMsg(source: .files, isPlaying: true, tracks: [
                TrackSpan(streamStartFrame: 0, trackOffsetSec: 0, title: "Intro", artist: nil, durationSec: nil),
                TrackSpan(streamStartFrame: 441_000, trackOffsetSec: 12.5, title: "Song \"2\"",
                          artist: "Artist / Band", durationSec: 245.3),
            ])),
            .nowPlaying(NowPlayingMsg(source: .none, isPlaying: false, tracks: [])),
            .status(status),
            .bye("slow"),
            .bye(""),
            .bye("protocol mismatch — ünïcode"),
            .ping(0),
            .ping(-1),
            .ping(Int64.max),
            .pending("Waiting for Studio Mac to accept this Mac"),
            .pending(""),
        ]
    }

    // MARK: Round trips

    func testRoundTripEveryMessageType() throws {
        var rng = WireTestRNG(seed: 0x5EED_0101)
        let messages = Self.allMessages(rng: &rng)
        XCTAssertEqual(Set(messages.map(\.typeByte)), Set(1...9), "fixture must cover every type")
        for message in messages {
            var framer = WireFramer()
            let decoded = try framer.push(WireCodec.encode(message))
            XCTAssertEqual(decoded, [message])
        }
    }

    func testFrameLayout() throws {
        let encoded = WireCodec.encode(.audio(AudioChunk(startFrame: 0x0102_0304_0506_0708, frameCount: 1,
                                                         samples: Data([0xAA, 0xBB, 0xCC, 0xDD]))))
        XCTAssertEqual(Array(encoded), [
            0, 0, 0, 17,                                      // length (type + payload), big-endian
            4,                                                // type = audio
            0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,   // startFrame, little-endian
            1, 0, 0, 0,                                       // frameCount, little-endian
            0xAA, 0xBB, 0xCC, 0xDD,
        ])
        XCTAssertEqual(Array(WireCodec.encode(.ping(1))), [0, 0, 0, 9, 8, 1, 0, 0, 0, 0, 0, 0, 0])
    }

    func testAudioOddSizes() throws {
        var rng = WireTestRNG(seed: 0xA0D10)
        for frames in [0, 1, 2, 3, 7, 441, 1023, AppConstants.maxFramesPerChunk - 1, AppConstants.maxFramesPerChunk] {
            let chunk = AudioChunk(startFrame: Int64(rng.next() >> 20), frameCount: frames,
                                   samples: rng.bytes(frames * 4))
            var framer = WireFramer()
            let decoded = try framer.push(WireCodec.encode(.audio(chunk)))
            XCTAssertEqual(decoded, [.audio(chunk)], "frames=\(frames)")
        }
    }

    // MARK: Streaming

    func testByteByByteStreaming() throws {
        var rng = WireTestRNG(seed: 0xB17E)
        let messages = Self.allMessages(rng: &rng)
        let stream = messages.reduce(into: Data()) { $0.append(WireCodec.encode($1)) }

        var framer = WireFramer()
        var decoded: [WireMessage] = []
        for byte in stream {
            decoded += try framer.push(Data([byte]))
        }
        XCTAssertEqual(decoded, messages)
    }

    func testRandomSplits() throws {
        var rng = WireTestRNG(seed: 0x5917_7000)
        let messages = Self.allMessages(rng: &rng)
            + (0..<20).map { i in .audio(AudioChunk(startFrame: Int64(i) * 4096, frameCount: 4096,
                                                     samples: rng.bytes(4096 * 4))) }
        let stream = messages.reduce(into: Data()) { $0.append(WireCodec.encode($1)) }

        for _ in 0..<5 {
            var framer = WireFramer()
            var decoded: [WireMessage] = []
            var offset = 0
            while offset < stream.count {
                let size = min(stream.count - offset, 1 + Int(rng.next() % 40_000))
                decoded += try framer.push(stream.subdata(in: offset..<(offset + size)))
                offset += size
            }
            XCTAssertEqual(decoded, messages)
        }
    }

    func testTwoMessagesInOnePush() throws {
        let first = WireMessage.bye("a")
        let second = WireMessage.ping(42)
        var data = WireCodec.encode(first)
        data.append(WireCodec.encode(second))
        // Plus the first 3 bytes of a third message, which must stay buffered.
        let third = WireCodec.encode(.ping(7))
        data.append(third.prefix(3))

        var framer = WireFramer()
        XCTAssertEqual(try framer.push(data), [first, second])
        XCTAssertEqual(try framer.push(third.dropFirst(3)), [.ping(7)])
    }

    // MARK: Errors

    func testOversizeLengthIsRejected() {
        let length = UInt32(wireMaxMessageBytes + 1)
        var framer = WireFramer()
        XCTAssertThrowsError(try framer.push(Self.lengthPrefix(length))) { error in
            XCTAssertEqual(error as? WireError, .messageTooLarge(wireMaxMessageBytes + 1))
        }
        var zero = WireFramer()
        XCTAssertThrowsError(try zero.push(Self.lengthPrefix(0) + Data([8]))) { error in
            XCTAssertEqual(error as? WireError, .messageTooLarge(0))
        }
    }

    func testMaximumLengthIsAccepted() throws {
        // A frame of exactly wireMaxMessageBytes is legal (audio with a matching sample count).
        let frames = (wireMaxMessageBytes - 1 - 12) / 4
        var rng = WireTestRNG(seed: 0x11A7)
        let chunk = AudioChunk(startFrame: 0, frameCount: frames, samples: rng.bytes(frames * 4))
        let encoded = WireCodec.encode(.audio(chunk))
        XCTAssertLessThanOrEqual(encoded.count - 4, wireMaxMessageBytes)
        var framer = WireFramer()
        XCTAssertEqual(try framer.push(encoded), [.audio(chunk)])
    }

    func testUnknownType() {
        var framer = WireFramer()
        XCTAssertThrowsError(try framer.push(Self.lengthPrefix(3) + Data([99, 1, 2]))) { error in
            XCTAssertEqual(error as? WireError, .unknownType(99))
        }
    }

    func testMalformedAudioLength() {
        // Header says 10 frames (40 bytes) but only 39 sample bytes follow.
        var body = Data([4])
        body.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
        body.append(contentsOf: [10, 0, 0, 0])
        body.append(Data(repeating: 0, count: 39))
        XCTAssertThrowsError(try Self.push(body)) { error in
            XCTAssertEqual(error as? WireError, .malformed("audio length"))
        }

        // Shorter than the 12-byte header.
        XCTAssertThrowsError(try Self.push(Data([4, 1, 2, 3]))) { error in
            XCTAssertEqual(error as? WireError, .malformed("audio header"))
        }
    }

    func testOutOfRangeValuesAreRejected() {
        var framer = WireFramer()
        XCTAssertThrowsError(try framer.push(WireCodec.encode(.audio(AudioChunk(startFrame: -1, frameCount: 0,
                                                                                samples: Data()))))) { error in
            guard case .malformed? = error as? WireError else { return XCTFail("expected .malformed, got \(error)") }
        }
        let badRate = SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 0, anchorFrame: 0, framesPerSecond: 0)
        var framer2 = WireFramer()
        XCTAssertThrowsError(try framer2.push(WireCodec.encode(.timeline(TimelineMsg(segments: [badRate]))))) { error in
            guard case .malformed? = error as? WireError else { return XCTFail("expected .malformed, got \(error)") }
        }
    }

    func testMalformedPingAndJSON() {
        XCTAssertThrowsError(try Self.push(Data([8, 1, 2, 3]))) { error in
            XCTAssertEqual(error as? WireError, .malformed("ping"))
        }
        XCTAssertThrowsError(try Self.push(Data([1]) + Data("{\"proto\":1}".utf8))) { error in
            guard case .malformed(let text)? = error as? WireError else {
                return XCTFail("expected .malformed, got \(error)")
            }
            XCTAssertTrue(text.hasPrefix("json"), text)
        }
        XCTAssertThrowsError(try Self.push(Data([3]) + Data("not json".utf8))) { error in
            guard case .malformed? = error as? WireError else { return XCTFail("expected .malformed, got \(error)") }
        }
    }

    func testPendingLayoutAndLongTextIsTruncated() throws {
        XCTAssertEqual(Array(WireCodec.encode(.pending("Hi"))), [0, 0, 0, 3, 9, 0x48, 0x69])
        // Display text: an oversized payload is cut to the string limit instead of dropping the link.
        let long = String(repeating: "w", count: WireLimits.maxStringBytes + 500)
        guard case .pending(let text)? = try Self.push(Data([9]) + Data(long.utf8)).first else {
            return XCTFail("expected pending")
        }
        XCTAssertEqual(text.utf8.count, WireLimits.maxStringBytes)
    }

    // MARK: Helpers

    private static func lengthPrefix(_ length: UInt32) -> Data {
        withUnsafeBytes(of: length.bigEndian) { Data($0) }
    }

    /// Frames `body` (type + payload) and pushes it through a fresh framer.
    @discardableResult
    private static func push(_ body: Data) throws -> [WireMessage] {
        var framer = WireFramer()
        return try framer.push(lengthPrefix(UInt32(body.count)) + body)
    }
}

/// Deterministic xorshift64 for test data.
private struct WireTestRNG {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func bytes(_ count: Int) -> Data {
        var words: [UInt64] = []
        words.reserveCapacity((count + 7) / 8)
        for _ in 0..<((count + 7) / 8) {
            words.append(next())
        }
        return words.withUnsafeBytes { Data($0.prefix(count)) }
    }
}
