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
            .hello(HelloMsg(deviceName: "Eduardo’s MacBook Air ✨", appVersion: "1.0")),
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
            .pairCommit(rng.bytes(PairingCode.nonceBytes)),
            .pairNonce(rng.bytes(PairingCode.nonceBytes)),
            .pairReveal(rng.bytes(PairingCode.nonceBytes)),
        ]
    }

    // MARK: Round trips

    func testRoundTripEveryMessageType() throws {
        var rng = WireTestRNG(seed: 0x5EED_0101)
        let messages = Self.allMessages(rng: &rng)
        XCTAssertEqual(Set(messages.map(\.typeByte)), Set(1...12), "fixture must cover every type")
        for message in messages {
            var framer = WireFramer()
            let decoded = try framer.push(WireCodec.encode(message))
            XCTAssertEqual(decoded, [message])
        }
    }

    func testEncodeBodyIsTheFrameWithoutItsLengthPrefix() throws {
        // What a SecureChannel record carries.
        var rng = WireTestRNG(seed: 0xB0D1)
        for message in Self.allMessages(rng: &rng) {
            let body = WireCodec.encodeBody(message)
            XCTAssertEqual(body.first, message.typeByte)
            XCTAssertEqual(Self.lengthPrefix(UInt32(body.count)) + body, WireCodec.encode(message))
            XCTAssertEqual(try WireCodec.decode(body: body), message)
        }
    }

    func testHelloCarriesNoDeviceID() throws {
        // Speakers are identified by their handshake key; hello has nothing to copy.
        let body = WireCodec.encodeBody(.hello(HelloMsg(deviceName: "Desk", appVersion: "2.0")))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body.dropFirst()) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["proto", "deviceName", "appVersion"])
        // A v1 hello's extra field is ignored rather than an error (the Host refuses v1 before this).
        let v1 = Data([1]) + Data(#"{"proto":1,"deviceName":"Old","deviceID":"x","appVersion":"1.0"}"#.utf8)
        XCTAssertEqual(try WireCodec.decode(body: v1), .hello(HelloMsg(proto: 1, deviceName: "Old", appVersion: "1.0")))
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

    func testDecodingErrorsDoNotQuoteThePeer() throws {
        // An unknown enum value: the decoder's own message quotes it, bidi override and all, and
        // the error ends up in the Speaker's "Connection lost: …" line.
        let source = "Studio\u{202E}" + String(repeating: "x", count: 50_000)
        let body = Data([5]) + Data(#"{"source":"\#(source)","isPlaying":false,"tracks":[]}"#.utf8)
        XCTAssertThrowsError(try WireCodec.decode(body: body)) { error in
            XCTAssertEqual(error as? WireError, .malformed("json: invalid value at source"))
        }
        // Where, and which kind of error; never the value.
        XCTAssertThrowsError(try WireCodec.decode(body: Data([1]) + Data(#"{"proto":"‮x"}"#.utf8))) { error in
            XCTAssertEqual(error as? WireError, .malformed("json: type mismatch at proto"))
        }
        XCTAssertThrowsError(try WireCodec.decode(body: Data([1]) + Data(#"{"proto":2}"#.utf8))) { error in
            XCTAssertEqual(error as? WireError, .malformed("json: missing key at deviceName"))
        }
        XCTAssertThrowsError(try WireCodec.decode(body: Data([3]) + Data("\u{202E}not json".utf8))) { error in
            XCTAssertEqual(error as? WireError, .malformed("json: invalid value"))
        }
        let track = #"{"streamStartFrame":"\#u{202E}","trackOffsetSec":0,"title":"t"}"#
        XCTAssertThrowsError(try WireCodec.decode(body: Data([5]) + Data(#"{"source":"files","isPlaying":true,"tracks":[\#(track)]}"#.utf8))) { error in
            XCTAssertEqual(error as? WireError, .malformed("json: type mismatch at tracks.0.streamStartFrame"))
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

    // MARK: Display text

    func testDisplayNameDropsBidiControlsAndInvisibleCharacters() {
        // An RLO would show "Kitchen" + reversed text, making one name look like another.
        XCTAssertEqual(WireText.displayName("Kitchen\u{202E}moorgnivi\u{202C}L"), "KitchenmoorgniviL")
        for control in ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}", "\u{00AD}", "\u{2066}", "\u{2069}",
                        "\u{200E}", "\u{061C}", "\u{0000}", "\u{0007}", "\u{007F}", "\u{009B}", "\u{E000}",
                        "\u{F8FF}", "\u{0378}", "\u{E0041}"] {
            XCTAssertEqual(WireText.displayName("Stu\(control)dio"), "Studio", control.unicodeScalars.map { $0.value }.description)
        }
        // Marks and emoji presentation selectors are not format characters and stay.
        XCTAssertEqual(WireText.displayName("Cafe\u{0301} ☕\u{FE0F}"), "Cafe\u{0301} ☕\u{FE0F}")
        XCTAssertEqual(WireText.displayName("Eduardo’s MacBook Air ✨"), "Eduardo’s MacBook Air ✨")
    }

    func testDisplayNameCannotLookBlankOrStackMarks() {
        // Letters and marks that draw nothing: an all-filler name is no name.
        for filler in ["\u{3164}", "\u{115F}", "\u{1160}", "\u{FFA0}", "\u{034F}", "\u{17B4}"] {
            XCTAssertEqual(WireText.displayName(String(repeating: filler, count: 5)), "Unnamed Mac",
                           filler.unicodeScalars.map { $0.value }.description)
            XCTAssertEqual(WireText.displayName("Stu\(filler)dio"), "Studio")
        }
        // 450 combining marks on one letter: 7 Characters, under every byte limit, and drawn over
        // the rows above and below. Four per Character stay.
        let stacked = "Kitchen" + String(repeating: "\u{0301}\u{0316}", count: 225)
        XCTAssertLessThanOrEqual(stacked.utf8.count, WireLimits.maxStringBytes)
        XCTAssertEqual(WireText.displayName(stacked), "Kitchen" + String(repeating: "\u{0301}\u{0316}", count: 2))
        XCTAssertEqual(WireText.displayText("\u{20DD}\u{20DD}\u{20DD}\u{20DD}\u{20DD}x", maxCharacters: 9),
                       "\u{20DD}\u{20DD}\u{20DD}\u{20DD}x", "enclosing marks count too")
        // Real text keeps its marks: Vietnamese (decomposed), pointed Hebrew, a Devanagari conjunct,
        // a keycap emoji.
        for real in ["Vie\u{0323}\u{0302}t", "\u{05E9}\u{05BC}\u{05C1}\u{05B8}\u{0591}", "स्त्र्यं", "1\u{FE0F}\u{20E3}"] {
            XCTAssertEqual(WireText.displayName(real), real)
        }
    }

    func testDisplayNameIsOneLine() {
        XCTAssertEqual(WireText.displayName("Living\nRoom\r\nMac\tPro"), "Living Room Mac Pro")
        XCTAssertEqual(WireText.displayName("a\u{2028}b\u{2029}c\u{0085}d\u{000B}e\u{000C}f"), "a b c d e f")
        // Runs of any whitespace (also no-break and ideographic spaces) become one space; trimmed.
        XCTAssertEqual(WireText.displayName("  \n Desk \u{00A0}\u{3000}\t Mac \u{200B}\n "), "Desk Mac")
        XCTAssertEqual(WireText.displayName("A \u{200B} B"), "A B", "a dropped character doesn't split a run")
    }

    func testDisplayNameIsCappedAndNeverEmpty() {
        XCTAssertEqual(WireText.displayName(String(repeating: "n", count: 1024)), String(repeating: "n", count: 64))
        // Characters, not bytes or scalars: a flag is one Character of two scalars, 8 bytes.
        XCTAssertEqual(WireText.displayName(String(repeating: "🇧🇷", count: 100)), String(repeating: "🇧🇷", count: 64))
        XCTAssertEqual(WireText.displayName("abc def", maxCharacters: 4), "abc", "no trailing space after the cut")
        XCTAssertEqual(WireText.displayName(String(repeating: "x", count: 70) + "\u{202E}"), String(repeating: "x", count: 64))
        for empty in ["", "   ", "\n\t", "\u{202E}\u{200B}", "\u{E000}"] {
            XCTAssertEqual(WireText.displayName(empty), "Unnamed Mac")
        }
        XCTAssertEqual(WireText.displayText("\u{202E} \u{200B}", maxCharacters: 10), "", "displayText may be empty")
        XCTAssertEqual(WireText.displayText("Line\nbreak\u{202E}", maxCharacters: 7), "Line br")
    }

    func testPeerDisplayStringsAreCleanedWhenDecoded() throws {
        var status = Self.status
        status.outputDevice = "\u{202E}Speakers\n\u{200B}" + String(repeating: "d", count: 300)
        guard case .status(let decoded)? = try Self.push(WireCodec.encodeBody(.status(status))).first else {
            return XCTFail("expected status")
        }
        XCTAssertEqual(decoded.outputDevice, "Speakers " + String(repeating: "d", count: 128 - 9))
        XCTAssertEqual(decoded.outputDevice.count, 128)

        let title = "Song\u{202E}\n" + String(repeating: "t", count: 600)
        let nowPlaying = NowPlayingMsg(source: .files, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: 0, trackOffsetSec: 0, title: title, artist: "\tBand\u{200D}\r\nName ", durationSec: nil),
            TrackSpan(streamStartFrame: 1, trackOffsetSec: 0, title: "\u{2066}", artist: nil, durationSec: nil),
        ])
        guard case .nowPlaying(let message)? = try Self.push(WireCodec.encodeBody(.nowPlaying(nowPlaying))).first else {
            return XCTFail("expected nowPlaying")
        }
        XCTAssertEqual(message.tracks[0].title, "Song " + String(repeating: "t", count: 256 - 5))
        XCTAssertEqual(message.tracks[0].artist, "Band Name")
        XCTAssertEqual(message.tracks[1].title, "", "an empty title stays empty")
        XCTAssertNil(message.tracks[1].artist)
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
