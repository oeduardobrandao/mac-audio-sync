import Foundation

// Wire protocol between Host and Speakers (TCP).
// Message: [UInt32 big-endian length of (type + payload)] [UInt8 type] [payload]
// Control payloads are JSON; audio payload is binary (see AudioChunk).
// On the wire every message travels inside a SecureChannel record (Noise XX handshake first);
// only a plaintext `bye` refusing a connection before the handshake is sent as is.

public let wireProtocolVersion = 2
public let bonjourServiceType = "_macaudiosync._tcp"
/// Upper bound for one framed message (type + payload). Larger frames are a protocol error.
public let wireMaxMessageBytes = 4 * 1024 * 1024

public enum ChannelMode: Int, Codable, CaseIterable, Sendable {
    case stereo = 0, left = 1, right = 2, mono = 3, swapped = 4

    public var label: String {
        switch self {
        case .stereo: return "Stereo"
        case .left: return "Left"
        case .right: return "Right"
        case .mono: return "Mono"
        case .swapped: return "Swapped"
        }
    }
}

/// A run of stream frames mapped onto the Host clock:
/// frame f is heard at `anchorHostNs + (f - anchorFrame) * 1e9 / framesPerSecond`.
/// Valid frames: [startFrame, endFrame) — endFrame nil while open.
public struct SegmentInfo: Codable, Equatable, Sendable {
    public var id: UInt64
    public var startFrame: Int64
    public var endFrame: Int64?
    public var anchorHostNs: Int64
    public var anchorFrame: Double
    public var framesPerSecond: Double

    public init(id: UInt64, startFrame: Int64, endFrame: Int64?, anchorHostNs: Int64,
                anchorFrame: Double, framesPerSecond: Double) {
        self.id = id
        self.startFrame = startFrame
        self.endFrame = endFrame
        self.anchorHostNs = anchorHostNs
        self.anchorFrame = anchorFrame
        self.framesPerSecond = framesPerSecond
    }

    /// Stream frame (fractional) heard at host time `hostNs`, ignoring the valid range.
    public func frame(atHostNs hostNs: Int64) -> Double {
        let (delta, overflow) = hostNs.subtractingReportingOverflow(anchorHostNs)
        let deltaNs = overflow ? Double(hostNs) - Double(anchorHostNs) : Double(delta)
        return anchorFrame + deltaNs * framesPerSecond / 1e9
    }

    /// Host time at which `frame` is heard (saturating; never traps on hostile values).
    public func hostNs(atFrame frame: Double) -> Int64 {
        let deltaNs = ((frame - anchorFrame) * 1e9 / framesPerSecond).rounded()
        guard deltaNs.isFinite else { return anchorHostNs }
        let clamped = Int64(min(max(deltaNs, -WireLimits.maxTimeNs), WireLimits.maxTimeNs))
        let (sum, overflow) = anchorHostNs.addingReportingOverflow(clamped)
        return overflow ? (clamped > 0 ? Int64.max : Int64.min) : sum
    }

    /// Rejects values a well-behaved Host never sends (protects arithmetic downstream).
    func validate() throws {
        guard framesPerSecond.isFinite, (WireLimits.minRate...WireLimits.maxRate).contains(framesPerSecond),
              anchorFrame.isFinite, abs(anchorFrame) <= WireLimits.maxFrameDouble,
              (0...WireLimits.maxFrame).contains(startFrame),
              (0...Int64(WireLimits.maxTimeNs)).contains(anchorHostNs) else {
            throw WireError.malformed("segment out of range")
        }
        if let end = endFrame, !(startFrame...WireLimits.maxFrame).contains(end) {
            throw WireError.malformed("segment end out of range")
        }
    }

    public func contains(frame: Double) -> Bool {
        frame >= Double(startFrame) && (endFrame.map { frame < Double($0) } ?? true)
    }
}

/// One track's placement in the stream, for "now playing" display on every device.
/// The track's position p (seconds) is at stream frame `streamStartFrame + (p - trackOffsetSec) * rate`
/// within the segment containing `streamStartFrame`.
public struct TrackSpan: Codable, Equatable, Sendable {
    public var streamStartFrame: Int64
    public var trackOffsetSec: Double
    public var title: String
    public var artist: String?
    public var durationSec: Double?

    public init(streamStartFrame: Int64, trackOffsetSec: Double, title: String, artist: String?, durationSec: Double?) {
        self.streamStartFrame = streamStartFrame
        self.trackOffsetSec = trackOffsetSec
        self.title = title
        self.artist = artist
        self.durationSec = durationSec
    }
}

/// Speaker → Host, the first record on every connection. Carries nothing the Host trusts: a Speaker
/// is identified by the key its handshake proves (SecureChannel.remoteFingerprint), never by hello.
public struct HelloMsg: Codable, Equatable, Sendable {
    public var proto: Int
    public var deviceName: String
    public var appVersion: String
    public init(proto: Int = wireProtocolVersion, deviceName: String, appVersion: String) {
        self.proto = proto; self.deviceName = deviceName; self.appVersion = appVersion
    }
}

public struct WelcomeMsg: Codable, Equatable, Sendable {
    public var proto: Int
    public var hostName: String
    public var sessionID: String
    /// UDP port of the Host's clock server.
    public var timePort: UInt16
    public init(proto: Int = wireProtocolVersion, hostName: String, sessionID: String, timePort: UInt16) {
        self.proto = proto; self.hostName = hostName; self.sessionID = sessionID; self.timePort = timePort
    }
}

/// Complete set of segments that may still be heard (Host prunes finished ones). Idempotent.
public struct TimelineMsg: Codable, Equatable, Sendable {
    public var segments: [SegmentInfo]
    public init(segments: [SegmentInfo]) { self.segments = segments }
}

public enum SourceKind: String, Codable, Sendable {
    case none, files, systemAudio, clicks
}

public struct NowPlayingMsg: Codable, Equatable, Sendable {
    public var source: SourceKind
    public var isPlaying: Bool
    /// Most recent spans first is NOT required; receivers pick the span with the largest
    /// streamStartFrame <= current position.
    public var tracks: [TrackSpan]
    public init(source: SourceKind, isPlaying: Bool, tracks: [TrackSpan]) {
        self.source = source; self.isPlaying = isPlaying; self.tracks = tracks
    }
}

/// Speaker → Host, about once per second.
public struct StatusMsg: Codable, Equatable, Sendable {
    public var clockSynced: Bool
    public var clockRttMs: Double
    public var clockJitterMs: Double
    public var syncErrorMs: Double
    public var playing: Bool
    public var bufferedMs: Double
    public var underruns: UInt64
    public var channelMode: ChannelMode
    public var volume: Float
    public var trimMs: Double
    public var outputDevice: String
    public var outputLatencyMs: Double

    public init(clockSynced: Bool, clockRttMs: Double, clockJitterMs: Double, syncErrorMs: Double,
                playing: Bool, bufferedMs: Double, underruns: UInt64, channelMode: ChannelMode,
                volume: Float, trimMs: Double, outputDevice: String, outputLatencyMs: Double) {
        self.clockSynced = clockSynced; self.clockRttMs = clockRttMs; self.clockJitterMs = clockJitterMs
        self.syncErrorMs = syncErrorMs; self.playing = playing; self.bufferedMs = bufferedMs
        self.underruns = underruns; self.channelMode = channelMode; self.volume = volume
        self.trimMs = trimMs; self.outputDevice = outputDevice; self.outputLatencyMs = outputLatencyMs
    }
}

/// Binary audio payload: [Int64 LE startFrame][UInt32 LE frameCount][Int16 LE interleaved stereo × frameCount]
public struct AudioChunk: Equatable, Sendable {
    public var startFrame: Int64
    public var frameCount: Int
    /// Interleaved stereo Int16 little-endian, exactly frameCount * 4 bytes.
    public var samples: Data
    public init(startFrame: Int64, frameCount: Int, samples: Data) {
        self.startFrame = startFrame; self.frameCount = frameCount; self.samples = samples
    }
}

public enum WireMessage: Equatable, Sendable {
    case hello(HelloMsg)
    case welcome(WelcomeMsg)
    case timeline(TimelineMsg)
    case audio(AudioChunk)
    case nowPlaying(NowPlayingMsg)
    case status(StatusMsg)
    case bye(String)
    case ping(Int64)
    /// Host → Speaker: connected but waiting for the Host user to accept this Mac (human-readable text).
    case pending(String)
    /// Pairing (see PairingCode), each exactly 32 bytes. Host → Speaker: commitment to the Host nonce.
    case pairCommit(Data)
    /// Speaker → Host: the Speaker nonce.
    case pairNonce(Data)
    /// Host → Speaker: the Host nonce.
    case pairReveal(Data)

    var typeByte: UInt8 {
        switch self {
        case .hello: return 1
        case .welcome: return 2
        case .timeline: return 3
        case .audio: return 4
        case .nowPlaying: return 5
        case .status: return 6
        case .bye: return 7
        case .ping: return 8
        case .pending: return 9
        case .pairCommit: return 10
        case .pairNonce: return 11
        case .pairReveal: return 12
        }
    }
}

/// Bounds applied to every decoded message so a hostile peer can't make arithmetic trap.
enum WireLimits {
    static let maxFrame: Int64 = 1 << 52
    static let maxFrameDouble = Double(1 << 52)
    static let maxTimeNs = Double(1 << 62)
    static let minRate = 4_000.0
    static let maxRate = 768_000.0
    static let maxSegments = 64
    static let maxTracks = 256
    static let maxStringBytes = 1024
    /// Display caps (WireText), in Characters: StatusMsg.outputDevice, TrackSpan title / artist.
    static let maxDeviceCharacters = 128
    static let maxTitleCharacters = 256
}

/// Cleans text a peer sent before it is stored, shown or logged: line breaks, tabs and other
/// whitespace become single spaces; control, format (bidi overrides such as U+202E, zero-width
/// characters), private-use, surrogate and unassigned scalars are dropped, and so are the other
/// default-ignorable ones (Hangul fillers, the combining grapheme joiner) except variation
/// selectors; a Character keeps at most `maxMarksPerCharacter` nonspacing or enclosing marks; the
/// result is trimmed and cut to a number of Characters. So a name can't span lines, reorder the
/// text around it, hide characters, look blank, or stack marks over the rows around it, and stays
/// short enough for one row of UI.
public enum WireText {
    /// Enough for real text (Vietnamese, Hebrew points with cantillation, Devanagari conjuncts),
    /// not for a stack that draws over the lines above and below.
    static let maxMarksPerCharacter = 4

    /// A device or Host name: at most `maxCharacters`, never empty ("Unnamed Mac").
    public static func displayName(_ s: String, maxCharacters: Int = 64) -> String {
        let text = displayText(s, maxCharacters: maxCharacters)
        return text.isEmpty ? "Unnamed Mac" : text
    }

    /// Any other display string (output device, track title…): the same filtering, the caller's
    /// cap, and empty stays empty.
    public static func displayText(_ s: String, maxCharacters: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in s.unicodeScalars {
            // Newlines, tabs and U+2028/U+2029 are White_Space (and the first two also Cc), so this
            // turns them into a space before the category filter could drop them.
            if scalar.properties.isWhitespace {
                pendingSpace = !scalars.isEmpty
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .surrogate, .unassigned:
                continue
            default:
                // Invisible by definition (U+3164 HANGUL FILLER is a letter, U+034F a mark), but
                // variation selectors pick a glyph's form (U+FE0F: ☕ drawn as an emoji).
                if scalar.properties.isDefaultIgnorableCodePoint && !scalar.properties.isVariationSelector {
                    continue
                }
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        var text = String(scalars)
        // Marks only stack within a Character, which the scalar loop can't see.
        if text.unicodeScalars.contains(where: isStackingMark) {
            var capped = String.UnicodeScalarView()
            for character in text {
                var marks = 0
                for scalar in character.unicodeScalars {
                    if isStackingMark(scalar) {
                        marks += 1
                        if marks > maxMarksPerCharacter { continue }
                    }
                    capped.append(scalar)
                }
            }
            text = String(capped)
        }
        guard text.count > maxCharacters else { return text }
        let cut = text.prefix(max(0, maxCharacters))
        return String(cut.last == " " ? cut.dropLast() : cut)
    }

    /// Drawn on top of (or around) the character before it rather than beside it.
    private static func isStackingMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark: return true
        default: return false
        }
    }
}

extension TrackSpan {
    func validate() throws {
        guard (0...WireLimits.maxFrame).contains(streamStartFrame),
              trackOffsetSec.isFinite, abs(trackOffsetSec) < 1e9,
              durationSec.map({ $0.isFinite && $0 >= 0 && $0 < 1e9 }) ?? true,
              title.utf8.count <= WireLimits.maxStringBytes,
              (artist?.utf8.count ?? 0) <= WireLimits.maxStringBytes else {
            throw WireError.malformed("track span out of range")
        }
    }
}

public enum WireError: Error, Equatable {
    case messageTooLarge(Int)
    case unknownType(UInt8)
    case malformed(String)
}

public enum WireCodec {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = []
        // Never fail to encode (a NaN in a status field would otherwise yield an empty payload);
        // decode() validates/sanitizes non-finite values per message type.
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }()

    /// Encode a message including the length prefix.
    public static func encode(_ message: WireMessage) -> Data {
        let body = encodeBody(message)
        var out = Data(capacity: 4 + body.count)
        var len = UInt32(body.count).bigEndian
        out.append(Data(bytes: &len, count: 4))
        out.append(body)
        return out
    }

    /// Encode a message body: type byte + payload, without the length prefix (what a
    /// SecureChannel record carries).
    public static func encodeBody(_ message: WireMessage) -> Data {
        var payload = Data()
        switch message {
        case .hello(let m): payload = (try? encoder.encode(m)) ?? Data()
        case .welcome(let m): payload = (try? encoder.encode(m)) ?? Data()
        case .timeline(let m): payload = (try? encoder.encode(m)) ?? Data()
        case .nowPlaying(let m): payload = (try? encoder.encode(m)) ?? Data()
        case .status(let m): payload = (try? encoder.encode(m)) ?? Data()
        case .bye(let reason): payload = Data(reason.utf8)
        case .pending(let text): payload = Data(text.utf8)
        case .pairCommit(let bytes), .pairNonce(let bytes), .pairReveal(let bytes): payload = bytes
        case .ping(let t):
            var le = t.littleEndian
            payload = Data(bytes: &le, count: 8)
        case .audio(let chunk):
            payload.reserveCapacity(12 + chunk.samples.count)
            var start = chunk.startFrame.littleEndian
            var count = UInt32(chunk.frameCount).littleEndian
            payload.append(Data(bytes: &start, count: 8))
            payload.append(Data(bytes: &count, count: 4))
            payload.append(chunk.samples)
        }
        var body = Data(capacity: 1 + payload.count)
        body.append(message.typeByte)
        body.append(payload)
        return body
    }

    /// Decode one message body (type byte + payload, without the length prefix).
    public static func decode(body: Data) throws -> WireMessage {
        guard let type = body.first else { throw WireError.malformed("empty body") }
        let payload = body.dropFirst()
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        do {
            switch type {
            case 1:
                let msg = try decoder.decode(HelloMsg.self, from: payload)
                guard [msg.deviceName, msg.appVersion].allSatisfy({ $0.utf8.count <= WireLimits.maxStringBytes }) else {
                    throw WireError.malformed("hello too long")
                }
                return .hello(msg)
            case 2:
                let msg = try decoder.decode(WelcomeMsg.self, from: payload)
                guard [msg.hostName, msg.sessionID].allSatisfy({ $0.utf8.count <= WireLimits.maxStringBytes }) else {
                    throw WireError.malformed("welcome too long")
                }
                return .welcome(msg)
            case 3:
                let msg = try decoder.decode(TimelineMsg.self, from: payload)
                guard msg.segments.count <= WireLimits.maxSegments else { throw WireError.malformed("too many segments") }
                try msg.segments.forEach { try $0.validate() }
                return .timeline(msg)
            case 4:
                guard payload.count >= 12 else { throw WireError.malformed("audio header") }
                let base = payload.startIndex
                let start = payload.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: Int64.self)) }
                let count = payload.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
                let samples = payload[(base + 12)...]
                guard samples.count == Int(count) * 4 else { throw WireError.malformed("audio length") }
                guard (0...WireLimits.maxFrame).contains(start) else { throw WireError.malformed("audio frame out of range") }
                return .audio(AudioChunk(startFrame: start, frameCount: Int(count), samples: Data(samples)))
            case 5:
                var msg = try decoder.decode(NowPlayingMsg.self, from: payload)
                guard msg.tracks.count <= WireLimits.maxTracks else { throw WireError.malformed("too many tracks") }
                try msg.tracks.forEach { try $0.validate() }
                // Shown on every Speaker: one clean line each (WireText).
                for i in msg.tracks.indices {
                    msg.tracks[i].title = WireText.displayText(msg.tracks[i].title, maxCharacters: WireLimits.maxTitleCharacters)
                    msg.tracks[i].artist = msg.tracks[i].artist.map {
                        WireText.displayText($0, maxCharacters: WireLimits.maxTitleCharacters)
                    }
                }
                return .nowPlaying(msg)
            case 6:
                // Display-only values: sanitize instead of dropping the connection.
                var msg = try decoder.decode(StatusMsg.self, from: payload)
                func finite(_ v: Double) -> Double { v.isFinite ? v : 0 }
                msg.clockRttMs = finite(msg.clockRttMs)
                msg.clockJitterMs = finite(msg.clockJitterMs)
                msg.syncErrorMs = finite(msg.syncErrorMs)
                msg.bufferedMs = finite(msg.bufferedMs)
                msg.trimMs = finite(msg.trimMs)
                msg.outputLatencyMs = finite(msg.outputLatencyMs)
                if !msg.volume.isFinite { msg.volume = 0 }
                msg.outputDevice = WireText.displayText(msg.outputDevice, maxCharacters: WireLimits.maxDeviceCharacters)
                return .status(msg)
            case 7: return .bye(String(decoding: payload.prefix(WireLimits.maxStringBytes), as: UTF8.self))
            case 9: return .pending(String(decoding: payload.prefix(WireLimits.maxStringBytes), as: UTF8.self))
            case 10, 11, 12:
                guard payload.count == PairingCode.nonceBytes else { throw WireError.malformed("pairing value") }
                let bytes = Data(payload)
                return type == 10 ? .pairCommit(bytes) : type == 11 ? .pairNonce(bytes) : .pairReveal(bytes)
            case 8:
                guard payload.count == 8 else { throw WireError.malformed("ping") }
                let t = payload.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: Int64.self)) }
                return .ping(t)
            default: throw WireError.unknownType(type)
            }
        } catch let e as WireError {
            throw e
        } catch {
            throw WireError.malformed(jsonFailure(error))
        }
    }

    /// What went wrong, without the decoder's own text: that can quote the peer's values (an
    /// unknown enum raw value, a number that doesn't fit), and the reason ends up on screen and in
    /// the log. Just the kind of error and where ("json: invalid value at source").
    static func jsonFailure(_ error: Error) -> String {
        guard let error = error as? DecodingError else { return "json" }
        let kind: String
        var path: [CodingKey]
        switch error {
        case .typeMismatch(_, let context): (kind, path) = ("type mismatch", context.codingPath)
        case .valueNotFound(_, let context): (kind, path) = ("missing value", context.codingPath)
        case .keyNotFound(let key, let context): (kind, path) = ("missing key", context.codingPath + [key])
        case .dataCorrupted(let context): (kind, path) = ("invalid value", context.codingPath)
        @unknown default: return "json"
        }
        // Our own CodingKeys and array indices; cleaned anyway, should a message ever have a
        // dictionary whose keys come from the peer.
        let location = WireText.displayText(path.map { $0.intValue.map(String.init) ?? $0.stringValue }
                                                .joined(separator: "."), maxCharacters: 64)
        return location.isEmpty ? "json: \(kind)" : "json: \(kind) at \(location)"
    }
}

/// Incremental de-framer for a TCP byte stream.
public struct WireFramer {
    private var buffer = Data()

    public init() {}

    /// Append received bytes and return all complete messages. Throws on protocol errors
    /// (the connection should then be closed).
    public mutating func push(_ data: Data) throws -> [WireMessage] {
        buffer.append(data)
        var messages: [WireMessage] = []
        while buffer.count >= 4 {
            let b = buffer.startIndex
            let len = Int(buffer[b]) << 24 | Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
            guard len >= 1, len <= wireMaxMessageBytes else { throw WireError.messageTooLarge(len) }
            guard buffer.count >= 4 + len else { break }
            let body = buffer.subdata(in: (b + 4)..<(b + 4 + len))
            buffer.removeSubrange(b..<(b + 4 + len))
            messages.append(try WireCodec.decode(body: body))
        }
        return messages
    }
}
