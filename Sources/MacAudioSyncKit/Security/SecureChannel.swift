import CryptoKit
import Foundation

public enum SecureChannelError: Error, Equatable, CustomStringConvertible {
    case frameTooLarge(Int)
    case unexpectedFrame(UInt8)
    /// The peer's handshake carries another protocol version (nil: none at all).
    case versionMismatch(UInt8?)
    case handshake(NoiseError)
    case decryptFailed
    case notEstablished
    case wire(WireError)

    public var description: String {
        switch self {
        case .frameTooLarge(let n): return "frame too large (\(n) bytes)"
        case .unexpectedFrame(let kind): return "unexpected frame kind \(kind)"
        case .versionMismatch(let v):
            return "protocol mismatch: peer speaks \(v.map(String.init) ?? "an unknown version"), "
                + "this app \(SecureChannel.version)"
        case .handshake(let e): return "handshake failed: \(e)"
        case .decryptFailed: return "decryption failed"
        case .notEstablished: return "channel not established"
        case .wire(let e): return "\(e)"
        }
    }
}

/// Framing and encryption for one Host↔Speaker TCP connection: a Noise XX handshake, then every
/// WireMessage travels as an authenticated, encrypted record. Not thread-safe — confine it to the
/// connection's queue, and send frames in the order they were produced (each record consumes a
/// nonce; a record that is sealed but never sent breaks the stream).
///
/// Frames keep the v1 shape `[u32 BE length of (kind + body)][kind][body]` so builds of different
/// versions recognise each other instead of failing on garbage:
///   kind 0x40  handshake: `[version][Noise handshake message]`
///   kind 0x41  record: ChaChaPoly(type byte + payload of one WireMessage) + tag; the 5 header
///              bytes are the associated data. Nonce = per-direction counter (TCP keeps order).
///   kind 1/7   a v1 peer's plaintext hello / bye, only recognised before the handshake ends.
/// A length beyond the bound is an error as soon as the 4 length bytes arrive: 8 KB before the
/// handshake completes, then 64 KB for the Host (responder) and a full-size message for a Speaker.
public final class SecureChannel {
    /// The Speaker initiates, the Host responds.
    public enum Role { case initiator, responder }

    public enum Event: Equatable {
        /// Bytes to write to the connection now, in order.
        case send(Data)
        /// The handshake finished: `remoteFingerprint` and `handshakeHash` are set and `seal` works.
        case established
        case message(WireMessage)
        /// Initiator only, before `established`: the Host refused in plaintext (an older Host, or a
        /// Host that is full). The connection should be closed.
        case plaintextBye(String)
        /// Responder only: a v1 Speaker said hello in plaintext. Reply with `plaintextBye(_:)`
        /// and close.
        case legacyHello
    }

    public static let version: UInt8 = 2
    static let handshakeKind: UInt8 = 0x40
    static let recordKind: UInt8 = 0x41
    static let legacyHelloKind: UInt8 = 1
    static let legacyByeKind: UInt8 = 7
    /// Bound on any frame before the handshake completes (handshake messages are < 100 bytes;
    /// this leaves room for a v1 peer's plaintext hello/bye).
    static let maxHandshakeFrameBytes = 8 * 1024
    /// Largest record frame (kind + sealed body) a Speaker receives: a full-size message.
    static let maxRecordFrameBytes = 1 + wireMaxMessageBytes + NoiseCipherState.tagBytes
    /// Largest record frame a Host receives. A Speaker only sends small messages (hello ≤ ~3 KB,
    /// status, ping, pairNonce, bye), so anything bigger is refused as soon as its length arrives
    /// instead of being buffered.
    static let maxResponderRecordFrameBytes = 64 * 1024
    /// Bound into the handshake hash: both sides must agree on it or the handshake fails.
    static let prologue = Data("MacAudioSync wire protocol 2".utf8)

    public let role: Role
    /// Bound on the length field of a record frame once established (kind + sealed body):
    /// `maxResponderRecordFrameBytes` for the Host, `maxRecordFrameBytes` for a Speaker.
    let maxIncomingRecordBytes: Int

    public init(role: Role, identity: IdentityKey) {
        self.role = role
        maxIncomingRecordBytes = Self.maxIncomingRecordBytes(for: role)
        handshake = NoiseXXHandshake(role: role == .initiator ? .initiator : .responder,
                                     staticKey: identity.privateKey, prologue: Self.prologue)
    }

    /// Tests: a fixed ephemeral key and/or another prologue.
    init(role: Role, identity: IdentityKey, prologue: Data,
         ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil) {
        self.role = role
        maxIncomingRecordBytes = Self.maxIncomingRecordBytes(for: role)
        handshake = NoiseXXHandshake(role: role == .initiator ? .initiator : .responder,
                                     staticKey: identity.privateKey, prologue: prologue, ephemeral: ephemeral)
    }

    public private(set) var isEstablished = false
    /// The peer's static public key, proven by the handshake (32 bytes). Set when established.
    public private(set) var remoteStaticKey: Data?
    /// KeyFingerprint of `remoteStaticKey`.
    public var remoteFingerprint: String? { remoteStaticKey.map { KeyFingerprint.of(publicKey: $0) } }
    /// Noise handshake hash; identical on both ends of one handshake. Set when established.
    public private(set) var handshakeHash: Data?

    private var handshake: NoiseXXHandshake
    /// Internal (read-only) so tests can seal a record by hand with other associated data.
    private(set) var sendCipher: NoiseCipherState?
    private var receiveCipher: NoiseCipherState?
    private var buffer = Data()
    private var started = false

    /// Initiator: the first handshake frame, to send as soon as the connection is up.
    public func start() throws -> Data {
        guard role == .initiator, !started else { throw SecureChannelError.handshake(.wrongState) }
        started = true
        return try writeHandshakeFrame()
    }

    /// Feeds received bytes. Throws on any protocol or authentication error; the connection must
    /// then be closed (after a `plaintextBye` if not established, a sealed bye otherwise).
    ///
    /// Linear in the bytes received: complete frames are read behind a cursor and the consumed
    /// prefix is dropped once per call, so thousands of tiny records in one read cost no more per
    /// byte than one big record.
    public func receive(_ data: Data) throws -> [Event] {
        buffer.append(data)
        var events: [Event] = []
        var cursor = buffer.startIndex
        var goingAway = false
        while buffer.endIndex - cursor >= 4 {
            let length = Int(buffer[cursor]) << 24 | Int(buffer[cursor + 1]) << 16
                | Int(buffer[cursor + 2]) << 8 | Int(buffer[cursor + 3])
            let limit = isEstablished ? maxIncomingRecordBytes : Self.maxHandshakeFrameBytes
            guard length >= 1, length <= limit else { throw SecureChannelError.frameTooLarge(length) }
            guard buffer.endIndex - cursor >= 4 + length else { break }
            let header = buffer.subdata(in: cursor..<(cursor + 5))
            let kind = buffer[cursor + 4]
            let body = buffer.subdata(in: (cursor + 5)..<(cursor + 4 + length))
            cursor += 4 + length

            let frameEvents = try handleFrame(kind: kind, header: header, body: body)
            events.append(contentsOf: frameEvents)
            if frameEvents.contains(where: { $0 == .legacyHello || Self.isPlaintextBye($0) }) {
                goingAway = true
                break   // the connection is going away; ignore anything after it
            }
        }
        if goingAway {
            buffer.removeAll()
        } else if cursor > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<cursor)
        }
        return events
    }

    /// Encrypts one message as a record frame. Only after `established`.
    public func seal(_ message: WireMessage) throws -> Data {
        try seal(body: WireCodec.encodeBody(message))
    }

    /// Encrypts an already encoded message body (type byte + payload, `WireCodec.encodeBody`), so a
    /// broadcast can encode once and seal per connection.
    public func seal(body: Data) throws -> Data {
        guard isEstablished, var cipher = sendCipher else { throw SecureChannelError.notEstablished }
        guard !body.isEmpty, body.count <= wireMaxMessageBytes else {
            throw SecureChannelError.wire(.messageTooLarge(body.count))
        }
        var frame = Data(capacity: 5 + body.count + NoiseCipherState.tagBytes)
        var length = UInt32(1 + body.count + NoiseCipherState.tagBytes).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(Self.recordKind)
        do {
            frame.append(try cipher.encrypt(ad: frame, plaintext: body))
        } catch let error as NoiseError {
            throw SecureChannelError.handshake(error)
        }
        sendCipher = cipher
        return frame
    }

    /// A v1-format plaintext bye, for refusing a connection before (or instead of) the handshake.
    /// Both v1 builds and this one show its reason.
    public static func plaintextBye(_ reason: String) -> Data {
        WireCodec.encode(.bye(reason))
    }

    // MARK: Frames

    private func handleFrame(kind: UInt8, header: Data, body: Data) throws -> [Event] {
        if isEstablished {
            guard kind == Self.recordKind, var cipher = receiveCipher else {
                throw SecureChannelError.unexpectedFrame(kind)
            }
            let plaintext: Data
            do {
                plaintext = try cipher.decrypt(ad: header, ciphertext: body)
            } catch {
                throw SecureChannelError.decryptFailed
            }
            receiveCipher = cipher
            do {
                return [.message(try WireCodec.decode(body: plaintext))]
            } catch let error as WireError {
                throw SecureChannelError.wire(error)
            }
        }

        switch kind {
        case Self.handshakeKind:
            guard let version = body.first, version == Self.version else {
                throw SecureChannelError.versionMismatch(body.first)
            }
            return try readHandshake(Data(body.dropFirst()))
        case Self.legacyByeKind where role == .initiator:
            return [.plaintextBye(String(decoding: body.prefix(WireLimits.maxStringBytes), as: UTF8.self))]
        case Self.legacyHelloKind where role == .responder && handshake.messageIndex == 0:
            return [.legacyHello]
        default:
            throw SecureChannelError.unexpectedFrame(kind)
        }
    }

    private func readHandshake(_ message: Data) throws -> [Event] {
        // The initiator must have sent its first message before it can receive anything.
        guard role == .responder || started else { throw SecureChannelError.handshake(.wrongState) }
        do {
            _ = try handshake.readMessage(message)
            var events: [Event] = []
            if handshake.isOurTurnToWrite {
                events.append(.send(try writeHandshakeFrame()))
            }
            if handshake.isComplete {
                let (send, receive) = try handshake.split()
                sendCipher = send
                receiveCipher = receive
                remoteStaticKey = handshake.remoteStatic?.rawRepresentation
                handshakeHash = handshake.handshakeHash
                isEstablished = true
                events.append(.established)
            }
            return events
        } catch let error as NoiseError {
            throw SecureChannelError.handshake(error)
        }
    }

    private func writeHandshakeFrame() throws -> Data {
        let message: Data
        do {
            message = try handshake.writeMessage()
        } catch let error as NoiseError {
            throw SecureChannelError.handshake(error)
        }
        var frame = Data(capacity: 6 + message.count)
        var length = UInt32(2 + message.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(Self.handshakeKind)
        frame.append(Self.version)
        frame.append(message)
        return frame
    }

    private static func maxIncomingRecordBytes(for role: Role) -> Int {
        role == .responder ? maxResponderRecordFrameBytes : maxRecordFrameBytes
    }

    private static func isPlaintextBye(_ event: Event) -> Bool {
        if case .plaintextBye = event { return true }
        return false
    }
}
